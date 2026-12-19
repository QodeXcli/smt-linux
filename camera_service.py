#!/usr/bin/env python3
"""
SMT Industrial Dual-Camera Video & Micron Calibration Service
- Camera 0: MV-CB060-10GM-S-W (GigE Top Mark Camera, 3072x2048)
- Camera 1: MV-CU013-A0UM (USB3 Bottom Fly Camera, 1280x1024)
- Port: 8082
- Features:
  * Top & Bottom MJPEG streaming
  * High-Res Snapshots
  * Sub-Micron Nozzle Tip Computer Vision Auto-Centering (0201 Ready)
  * Concentric 10um, 25um, 50um, 100um Reticle Overlay
  * Hardware UDP Red LED Lights (1025q/k & 10190q/k)
  * /api/v2: read-only measurements on fresh full-resolution RAW frames, with the camera's
    serial, pixel format and frame age checked (plan0201 section 5.1)
  * /api/v2/aoi: the top camera's inspection of placed parts, from a picture before and one after
    placing (aoi_core.py, docs/AOI.md)
"""

import sys
import os
import time
import math
import re
import socket
import threading
import json
import hashlib
import shutil
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
import cv2
import numpy as np

sys.path.append(r'C:\Program Files (x86)\MVS\Development\Samples\Python\MvImport')
try:
    from MvCameraControl_class import *
except Exception as e:
    print(f"Error importing MvCameraControl: {e}")

# The pure vision maths (dot plates, nozzle tips). Guarded like the SDK import above: if it is
# missing or broken, the streams and every existing endpoint keep working and only /api/v2
# answers, with "vision_unavailable" and the import error.
VCORE_ERROR = None
try:
    import vision_core as vcore
except Exception as e:
    vcore = None
    VCORE_ERROR = f"{type(e).__name__}: {e}"
    print(f"Error importing vision_core: {e}")

# The calibration sessions, their verdicts and the record store (plan0201 section 4). Guarded
# the same way: without it /api/v2/session/* and /api/v2/cal/* answer vision_unavailable, and
# the measurements above keep working.
VSESS_ERROR = None
try:
    import vision_session as vsess
except Exception as e:
    vsess = None
    VSESS_ERROR = f"{type(e).__name__}: {e}"
    print(f"Error importing vision_session: {e}")

# The inspection of placed parts (aoi_core.py, docs/AOI.md). Guarded the same way: without it
# /api/v2/aoi/* answers vision_unavailable and everything else keeps working.
AOI_ERROR = None
try:
    import aoi_core as aoi
except Exception as e:
    aoi = None
    AOI_ERROR = f"{type(e).__name__}: {e}"
    print(f"Error importing aoi_core: {e}")

PORT = 8082
HEAD_IP = "192.168.2.116"
HEAD_PORT = 2000
GANTRY_IP = "192.168.1.116"
GANTRY_PORT = 1000

# Optical scale: Approx 3.75 microns per pixel on Bottom Camera optics
MICRONS_PER_PIXEL = 3.75

# The Studio's live overlay (CameraWorker.grab_frames, bottom camera) finds the tip with a FIXED threshold of 45 grey
# levels: it fires only on a tip darker than that against a bright field (simulated: never on a face at 65 DN below a
# 215 DN field, never on a lit tip on a dark one). Its answer, offset, also drives autoCenterAi's X/Y jog and the
# wobble test's reading, so the detector is NOT replaced here. What is added is DISPLAY ONLY: every TIP_SEEN_EVERY-th
# frame the same crop is also given to vision_core.detect_tip_why, and what it says (found, or the WHY code) is shown
# beside the legacy answer, so "SEARCHING NOZZLE TIP..." no longer reads as "the tip is not there" when it is.
# A decision, not a measurement: nothing reads tip_seen to move anything.
# WARNING Not a safety function. The standing residuals are unchanged: a single-channel E-stop that needs a person;
# no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel limit; Y1/Y2
# racking undetected; the vendor boards acknowledge nothing, so a Z height is a belief; the effect of 106r on a Z lift
# is unproven.
TIP_SEEN_EVERY = 6


def _tip_seen(crop):
    """What vision_core.detect_tip_why says about the live crop, as plain numbers for the Studio: {"found": True,
    "r_px", "dx_px", "dy_px" (from the crop's centre), "soft"} or {"found": False, "why": code}; None where vision_core
    is not importable or the call raised. Display only."""
    if vcore is None:
        return None
    try:
        t, why = vcore.detect_tip_why(crop)
    except Exception:
        return None
    if t is None:
        return {"found": False, "why": why.get("code")}
    h, w = crop.shape[:2]
    return {"found": True, "r_px": round(float(t["r_px"]), 1), "dx_px": round(float(t["u"]) - (w - 1) / 2.0, 1),
            "dy_px": round(float(t["v"]) - (h - 1) / 2.0, 1), "soft": bool(t.get("soft"))}


def _tip_hint(seen):
    """The overlay's second line when the legacy check found nothing (cv2.putText: ASCII only)."""
    if seen and seen.get("found"):
        return "Tip IS in view (r %d px); this live check sees only tips < 45 DN" % int(round(seen["r_px"]))
    if seen and seen.get("why"):
        return "No tip found: %s" % seen["why"]
    return "Turn on Lower Red LED & Lower Nozzle Z"

# Shared state
camera_state = {
    "top": {
        "online": False, 
        "frame": None, 
        "fps": 0, 
        "model": "MV-CB060-10GM-S-W", 
        "light": False,
        "serial": None      # read from the device at open; None = not read (yet)
    },
    "bottom": {
        "online": False, 
        "frame": None, 
        "calib_frame": None, 
        "fps": 0, 
        "model": "MV-CU013-A0UM", 
        "light": False,
        "serial": None,
        "offset": {"detected": False, "dx_um": 0.0, "dy_um": 0.0, "radius_um": 0.0, "tip_seen": None},
        "offset_t": None    # time.monotonic() of the frame `offset` was measured on
    }
}

lock = threading.Lock()

# =======================================================================================
# Placement image archive  (Axiom A7: evidence is a product feature)
# =======================================================================================
# A Juki or an ASM keeps the picture its upward camera took of every part on the nozzle,
# bound to the placement it belongs to, so an operator can answer "why was R47 rejected"
# a shift later instead of guessing. This machine took the picture and threw it away: the
# only image that ever existed was the live MJPEG frame, overwritten ~30 times a second.
#
# The store here is CONTENT-ADDRESSED: the file name is the SHA-256 of the JPEG bytes.
#   evidence/images/<first 2 hex>/<full 64 hex>.jpg
#   evidence/records/<YYYY-MM-DD>.jsonl        one JSON object per line, append only
#
# Three things follow from content addressing, and they are the reason for it:
#   1. The record names an image by its hash, so an image cannot be quietly swapped for
#      another one. That is what makes the record evidence rather than a note.
#   2. Identical frames cost one file. A nozzle photographed twice in a row stores once.
#   3. Writing is idempotent, so a retried capture cannot produce a second copy.
#
# The ARCHIVED image is the CLEAN grayscale frame, not the annotated preview. Overlays
# are drawn for a human watching live; an archived image has to be re-measurable, and a
# crosshair burnt into the pixels is a measurement baked in at capture time.
#
# WARNING What is NOT claimed here:
#   * MICRONS_PER_PIXEL is approximate and unverified on this machine, so an offset
#     recorded in microns is in an unverified unit. Every record carries the scale it
#     was computed with AND "scale_verified": false, so a later run can be told apart
#     from this one rather than silently mixed with it.
#   * The archive proves what the camera saw. It proves nothing about where the part
#     ended up: this machine has no post-placement inspection.
#   * Nothing here is a safety function. An image is written after the fact and stops
#     nothing; the E-stop remains the only stop, and it needs a person.

EVIDENCE_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "evidence")
EVIDENCE_IMAGES = os.path.join(EVIDENCE_ROOT, "images")
EVIDENCE_RECORDS = os.path.join(EVIDENCE_ROOT, "records")

# Retention. Records are text and are never deleted - the whole run history stays
# readable. IMAGES are the bulk, so they are capped. When the cap is reached the oldest
# images belonging only to "ok" placements go first; an image belonging to any record
# whose outcome is not "ok" is never evicted, because those are the ones anybody ever
# goes back to look at.
EVIDENCE_IMAGE_BUDGET_BYTES = 2 * 1024 * 1024 * 1024  # 2 GiB

# Why a placement is being photographed. Kept to a closed set so a review screen can
# group by it instead of parsing free text.
EVIDENCE_KINDS = (
    "pick_verify",      # the part on the nozzle, bottom camera - the Juki-style shot
    "pick_reject",      # same shot, for a part vision refused
    "board_fiducial",   # the board mark, top camera
    "pre_place",        # the board under the nozzle before release, top camera
    "post_place",       # the same spot after release, top camera
    "nozzle_check",     # a bare nozzle, bottom camera (calibration / tip inspection)
    "manual",           # an operator pressed the button
    "calibration",      # the first and last full-resolution frames of a calibration session
                        # (/api/v2/session/<id>/finish); outcome "calibration", never pruned
)


def _evidence_dirs():
    for d in (EVIDENCE_IMAGES, EVIDENCE_RECORDS):
        try:
            os.makedirs(d, exist_ok=True)
        except Exception:
            pass


def _clean_jpeg(cam_key):
    """The archived frame: the grayscale image with no overlay drawn on it.

    Returns (jpeg_bytes, width, height) or (None, 0, 0) when the camera has produced
    nothing yet - which is reported as a failure, never as an empty image.
    """
    with lock:
        gray = camera_state.get(cam_key, {}).get("gray")
        gray = None if gray is None else gray.copy()
    if gray is None:
        return None, 0, 0
    ok, buf = cv2.imencode('.jpg', gray, [int(cv2.IMWRITE_JPEG_QUALITY), 92])
    if not ok:
        return None, 0, 0
    h, w = gray.shape[:2]
    return buf.tobytes(), int(w), int(h)


def _store_image(jpeg_bytes):
    """Write the bytes under their own hash. Returns the hex digest."""
    digest = hashlib.sha256(jpeg_bytes).hexdigest()
    sub = os.path.join(EVIDENCE_IMAGES, digest[:2])
    os.makedirs(sub, exist_ok=True)
    path = os.path.join(sub, digest + ".jpg")
    if not os.path.exists(path):
        # Write to a temporary name and rename, so a crash mid-write cannot leave a
        # truncated file sitting under a hash that promises its contents.
        tmp = path + ".part"
        with open(tmp, "wb") as f:
            f.write(jpeg_bytes)
        os.replace(tmp, path)
    return digest


def _image_path(digest):
    if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
        return None
    return os.path.join(EVIDENCE_IMAGES, digest[:2], digest + ".jpg")


def _append_record(rec):
    day = time.strftime("%Y-%m-%d", time.gmtime(rec["t"]))
    path = os.path.join(EVIDENCE_RECORDS, day + ".jsonl")
    with open(path, "a", encoding="utf-8") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")


def _read_records(limit=200, **filters):
    """Newest first, across day files, stopping once `limit` matches are collected."""
    try:
        days = sorted(os.listdir(EVIDENCE_RECORDS), reverse=True)
    except Exception:
        return []
    out = []
    for day in days:
        if not day.endswith(".jsonl"):
            continue
        try:
            with open(os.path.join(EVIDENCE_RECORDS, day), encoding="utf-8") as f:
                lines = f.readlines()
        except Exception:
            continue
        for line in reversed(lines):
            line = line.strip()
            if not line:
                continue
            try:
                rec = json.loads(line)
            except Exception:
                continue
            if all(str(rec.get(k, "")) == str(v) for k, v in filters.items() if v not in (None, "")):
                out.append(rec)
                if len(out) >= limit:
                    return out
    return out


def _evidence_stats():
    total = 0
    count = 0
    for root, _dirs, files in os.walk(EVIDENCE_IMAGES):
        for name in files:
            if name.endswith(".jpg"):
                count += 1
                try:
                    total += os.path.getsize(os.path.join(root, name))
                except Exception:
                    pass
    return {"images": count, "bytes": total, "budget_bytes": EVIDENCE_IMAGE_BUDGET_BYTES}


def _prune_images():
    """Evict oldest 'ok'-only images until the store is inside its budget, under _store_lock.

    The lock is the one every writer of an evidence image takes around its image writes and its
    row (_save_pick_evidence, _save_calibration). Without it a prune could run between a crop's
    write and its row: the image is then unprotected, and on an over-budget store it is deleted
    while the row that names it is still to come (C7 review).
    """
    with _store_lock:
        return _prune_images_unlocked()


def _prune_images_unlocked():
    """Evict oldest 'ok'-only images until the store is inside its budget. The caller holds
    _store_lock (see _prune_images).

    An image referenced by ANY record whose outcome is not "ok" is kept, however old.
    Records are never touched: a record whose image has been evicted keeps its hash and
    the review screen reports the image as pruned rather than as missing. Returns how
    many files were removed and how many bytes that freed.
    """
    protected = set()
    for rec in _read_records(limit=1000000):
        if rec.get("outcome") != "ok":
            # A pick_reject's crops are all of its evidence (C7): the three views, not only the one
            # named as 'image'.
            for dg in [rec.get("image")] + list(rec.get("crops") or []):
                if dg:
                    protected.add(dg)
    files = []
    for root, _dirs, names in os.walk(EVIDENCE_IMAGES):
        for name in names:
            if not name.endswith(".jpg"):
                continue
            path = os.path.join(root, name)
            try:
                files.append((os.path.getmtime(path), os.path.getsize(path), path, name[:-4]))
            except Exception:
                pass
    total = sum(f[1] for f in files)
    files.sort(key=lambda f: f[0])
    removed = 0
    freed = 0
    for _mtime, size, path, digest in files:
        if total <= EVIDENCE_IMAGE_BUDGET_BYTES:
            break
        if digest in protected:
            continue
        try:
            os.remove(path)
            total -= size
            freed += size
            removed += 1
        except Exception:
            pass
    return {"removed": removed, "freed_bytes": freed, "remaining_bytes": total,
            "protected": len(protected)}


# The part result's numbers that act on the gantry or the nozzle. A reject's answer carries none of them
# (its evidence row keeps them): camera_service nulls these keys in the answer's result for a non-ok verdict.
PART_CORRECTION_KEYS = ("correction", "correction_default", "r_steps", "rotate_deg", "rotate_deg_actual",
                        "gantry_add_mm")


def _save_pick_evidence(fin, sid):
    """Store a part session's verdict as evidence (C7), under _store_lock: the crops and their row
    are written as one step, so no prune can see the crops before their row names them.
    Returns (record id, the crops, the row). See _save_pick_evidence_unlocked for the content."""
    with _store_lock:
        return _save_pick_evidence_unlocked(fin, sid)


def _save_pick_evidence_unlocked(fin, sid):
    """Store a part session's verdict as evidence (C7): the crop of each of its three views (the
    clean grayscale frame, cut round the part - never an annotated picture), then one JSONL row
    per placement check, kind pick_verify when the verdict is ok and pick_reject otherwise. The row
    names its crops by digest (image is the middle view's; crops all three), carries the run
    context when the executor is the server (refdes = the run's ref, feeder, board), and the body
    the record id is the content address of. Its scale is 'gantry_commanded': no scale_verified and
    no microns_per_pixel go into it. Returns (record id, the crops' digests, the row). The caller
    holds _store_lock (see _save_pick_evidence)."""
    _evidence_dirs()
    body = fin["evidence"]
    kind = body["kind"]
    crops = []
    for view, fr in zip(body["views"], fin["frames"]):
        box = view["crop"]
        img = fr["img"]
        part = img[box["y0"]:box["y0"] + box["h"], box["x0"]:box["x0"] + box["w"]]
        if part.size == 0:
            raise RuntimeError("an evidence crop came out empty (view %s)" % view.get("k"))
        ok, buf = cv2.imencode('.jpg', part, [int(cv2.IMWRITE_JPEG_QUALITY), 95])
        if not ok:
            raise RuntimeError("JPEG encoding of an evidence crop failed")
        crops.append({"image": _store_image(buf.tobytes()), "w": int(part.shape[1]), "h": int(part.shape[0]),
                      "bytes": len(buf.tobytes()), "k": view.get("k"), "frame_seq": fr["seq"],
                      "frame_num": (view.get("frame") or {}).get("frame_num")})
    run = body.get("run") or {}
    rid = vcore.record_id(kind, body)
    now = time.time()
    row = {"t": now, "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)), "cam": "bottom",
           "kind": kind, "image": crops[1]["image"], "crops": [c["image"] for c in crops],
           "bytes": sum(c["bytes"] for c in crops), "width": crops[1]["w"], "height": crops[1]["h"],
           "outcome": body["outcome"], "nozzle": str(body["nozzle"]), "scale_source": "gantry_commanded",
           "session": sid, "evidence_id": rid, "pick": body}
    if run:
        row.update(refdes=run.get("ref"), feeder=run.get("feeder"), board=run.get("board"),
                   run_uid=run.get("run_uid"), attempt=run.get("attempt"))
    if body.get("reason"):
        row["note"] = str(body["reason"])
    # The caller holds _store_lock (see _save_pick_evidence): not taken again, it is not re-entrant.
    _append_record(row)
    return rid, crops, row


def capture_evidence(cam_key, kind, meta):
    """Photograph what the camera sees now and bind it to a placement.

    `meta` carries the placement context the caller knows (refdes, nozzle, feeder, seq,
    outcome, board). Nothing is invented: a field the caller did not supply is absent
    from the record rather than defaulted, so a review screen can tell "nozzle 3" from
    "nobody said which nozzle".
    """
    _evidence_dirs()
    jpeg, w, h = _clean_jpeg(cam_key)
    if jpeg is None:
        return {"success": False, "error": "camera has produced no frame"}
    digest = _store_image(jpeg)
    now = time.time()
    rec = {
        "t": now,
        "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
        "cam": cam_key,
        "kind": kind if kind in EVIDENCE_KINDS else "manual",
        "image": digest,
        "bytes": len(jpeg),
        "width": w,
        "height": h,
    }
    for key in ("refdes", "nozzle", "feeder", "seq", "outcome", "board", "note"):
        val = meta.get(key)
        if val not in (None, ""):
            rec[key] = val
    if cam_key == "bottom":
        with lock:
            off = dict(camera_state["bottom"]["offset"])
        rec["measured"] = off
        # WARNING The micron figures above rest on a scale nobody has verified on this
        # machine. Carried with the record so a later, measured run is distinguishable.
        rec["microns_per_pixel"] = MICRONS_PER_PIXEL
        rec["scale_verified"] = False
    _append_record(rec)
    return {"success": True, "record": rec}



# Per-camera image settings. exposure (us) and gain (dB) go to the camera through the MVS
# SDK; contrast / brightness are applied to the image here (preview, stream and detection).
# The vendor software darkened the bottom camera for nozzle calibration (exposure 200 in its
# camera file) so only the bright nozzle tip stood out.
cam_settings = {
    "top": {"exposure": None, "gain": None, "contrast": 1.0, "brightness": 0, "dirty": True, "sdk": {}},
    "bottom": {"exposure": None, "gain": None, "contrast": 1.0, "brightness": 0, "dirty": True, "sdk": {}},
}

def apply_sdk_settings(cam, key):
    st = cam_settings[key]
    res = {}
    # None = continuous auto (2) on the camera immediately (at startup or when Auto is clicked).
    if st["exposure"] is not None:
        res["ExposureAuto"] = cam.MV_CC_SetEnumValue("ExposureAuto", 0)
        res["ExposureTime"] = cam.MV_CC_SetFloatValue("ExposureTime", float(st["exposure"]))
        st["touched_exp"] = True
    else:
        res["ExposureAuto"] = cam.MV_CC_SetEnumValue("ExposureAuto", 2)
    if st["gain"] is not None:
        res["GainAuto"] = cam.MV_CC_SetEnumValue("GainAuto", 0)
        res["Gain"] = cam.MV_CC_SetFloatValue("Gain", float(st["gain"]))
        st["touched_gain"] = True
    else:
        res["GainAuto"] = cam.MV_CC_SetEnumValue("GainAuto", 2)
    st["sdk"] = {k: hex(v) for k, v in res.items()}
    st["dirty"] = False

# Top camera reference-mark detection (used to refine the gantry datum).
# Works on the 960x640 preview; offsets are in those pixels, positive = right / down.
# The mark is any fixed round feature on the frame (screw head, hole, round sticker): the
# round blob closest to the image centre wins.
top_mark = {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "t": 0.0}

def _kasa_circle_fit(xs, ys):
    """Algebraic Kasa circle fit: returns (cx, cy, r) or None."""
    n = len(xs)
    if n < 6:
        return None
    x = np.asarray(xs, dtype=np.float64)
    y = np.asarray(ys, dtype=np.float64)
    mx, my = x.mean(), y.mean()
    u, v = x - mx, y - my
    suu = np.dot(u, u)
    suv = np.dot(u, v)
    svv = np.dot(v, v)
    suuu = np.dot(u, u * u)
    svvv = np.dot(v, v * v)
    suvv = np.dot(u, v * v)
    svuu = np.dot(v, u * u)
    det = 2.0 * (suu * svv - suv * suv)
    if abs(det) < 1e-12:
        return None
    uc = (svv * (suuu + suvv) - suv * (svvv + svuu)) / det
    vc = (suu * (svvv + svuu) - suv * (suuu + suvv)) / det
    r = float(np.sqrt(max(0.0, uc * uc + vc * vc + (suu + svv) / n)))
    return float(mx + uc), float(my + vc), r


def _refine_fiducial_subpx(img, cx0, cy0, r0, mean_disc, mean_ring, rays=72):
    """Sub-pixel radial-edge circle fit on a bright solid fiducial disc."""
    h, w = img.shape[:2]
    pad = max(24, int(round(r0 * 2.4)))
    x1 = max(0, int(round(cx0)) - pad)
    y1 = max(0, int(round(cy0)) - pad)
    x2 = min(w, int(round(cx0)) + pad)
    y2 = min(h, int(round(cy0)) + pad)
    if x2 - x1 < 16 or y2 - y1 < 16:
        return cx0, cy0, r0, None
    patch = cv2.GaussianBlur(img[y1:y2, x1:x2].astype(np.float32), (3, 3), 0.7)
    ph, pw = patch.shape
    lcx, lcy = cx0 - x1, cy0 - y1
    # Step 1: intensity-weighted centroid above local midpoint inside 1.35 * r0
    yy, xx = np.mgrid[0:ph, 0:pw]
    rr = np.hypot(xx - lcx, yy - lcy)
    mid = 0.5 * (mean_disc + mean_ring)
    wt = np.clip(patch - mid, 0.0, None) * (rr <= r0 * 1.35)
    wsum = float(wt.sum())
    if wsum > 1e-3:
        lcx = float((wt * xx).sum() / wsum)
        lcy = float((wt * yy).sum() / wsum)
    # Step 2: 72 radial rays, parabolic sub-pixel peak of -dI/dr across [0.55*r0, 1.45*r0]
    r_lo = max(2.0, r0 * 0.55)
    r_hi = max(r_lo + 4.0, r0 * 1.45)
    n_rad = max(16, int(round((r_hi - r_lo) * 2.0)))
    rs = np.linspace(r_lo, r_hi, n_rad, dtype=np.float32)
    angles = np.linspace(0.0, 2.0 * np.pi, rays, endpoint=False, dtype=np.float32)
    exs, eys, strengths = [], [], []
    min_grad = max(1.5, (mean_disc - mean_ring) * 0.06)
    for ang in angles:
        ca, sa = float(np.cos(ang)), float(np.sin(ang))
        sx = (lcx + rs * ca).reshape(1, -1)
        sy = (lcy + rs * sa).reshape(1, -1)
        if sx.min() < 1 or sx.max() >= pw - 2 or sy.min() < 1 or sy.max() >= ph - 2:
            continue
        prof = cv2.remap(patch, sx, sy, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)[0]
        g = -(prof[2:] - prof[:-2]) * 0.5  # negative radial gradient (bright -> dark)
        k = int(np.argmax(g))
        gmax = float(g[k])
        if gmax < min_grad:
            continue
        dr = 0.0
        if 0 < k < len(g) - 1:
            denom = float(g[k - 1] - 2.0 * g[k] + g[k + 1])
            if abs(denom) > 1e-6:
                dr = float(np.clip(0.5 * (g[k - 1] - g[k + 1]) / denom, -0.5, 0.5))
        step = float(rs[1] - rs[0])
        re = float(rs[k + 1]) + dr * step
        exs.append(lcx + re * ca)
        eys.append(lcy + re * sa)
        strengths.append(gmax)
    if len(exs) < 16:
        return x1 + lcx, y1 + lcy, r0, None
    # Step 3: 2-pass trimmed Kasa circle fit (reject worst 20% outlier rays from glare/scratches)
    fit = _kasa_circle_fit(exs, eys)
    if fit is None:
        return x1 + lcx, y1 + lcy, r0, None
    fx, fy, fr = fit
    ex = np.asarray(exs, dtype=np.float64)
    ey = np.asarray(eys, dtype=np.float64)
    for _ in range(2):
        res = np.abs(np.hypot(ex - fx, ey - fy) - fr)
        keep = res <= max(1.0, float(np.percentile(res, 80)))
        if int(keep.sum()) < 16:
            break
        fit2 = _kasa_circle_fit(ex[keep], ey[keep])
        if fit2 is None:
            break
        fx, fy, fr = fit2
    rms = float(np.sqrt(np.mean((np.hypot(ex - fx, ey - fy) - fr) ** 2)))
    if not (r0 * 0.6 <= fr <= r0 * 1.45) or np.hypot(fx - lcx, fy - lcy) > r0 * 0.75:
        return x1 + lcx, y1 + lcy, r0, None
    return x1 + fx, y1 + fy, fr, rms


def detect_fiducial_disc(gray, raw=None, search_px=None, expected_r_px=None):
    """Detect a solid bright round PCB fiducial surrounded by a dark solder-mask clearance ring.

    Rejects vias and through-hole pads (which have dark holes in the centre), rectangular pads,
    and traces. When the full-resolution raw frame is supplied (e.g. 3072x2048), refines centre
    and radius via 72-ray sub-pixel radial-edge Kasa circle fitting and reports coordinates back
    in preview (gray) pixels for backward compatibility with cam_xx..yy matrices.
    """
    h, w = gray.shape[:2]
    cx, cy = w / 2.0, h / 2.0
    half = int(min(w, h) // 2) if search_px is None else max(30, min(int(search_px), int(min(w, h) // 2)))
    x1 = max(0, int(round(cx)) - half)
    y1 = max(0, int(round(cy)) - half)
    x2 = min(w, int(round(cx)) + half)
    y2 = min(h, int(round(cy)) + half)
    roi = gray[y1:y2, x1:x2]
    rh, rw = roi.shape
    if rh < 24 or rw < 24:
        return {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "kind": "fiducial", "reason": "roi_too_small"}

    blur = cv2.GaussianBlur(roi.astype(np.float32), (3, 3), 0.8)
    # Local background at two scales so small (0.5 mm) and large (2 mm) fiducials both pop
    bg = cv2.GaussianBlur(blur, (0, 0), 18.0)
    diff = blur - bg
    masks = []
    for k_thr in (14.0, 22.0, 32.0, 48.0):
        masks.append((diff >= k_thr).astype(np.uint8) * 255)
    # Also global Otsu on the ROI
    _, otsu = cv2.threshold(cv2.GaussianBlur(roi, (5, 5), 1.0), 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)
    masks.append(otsu)

    r_min = 4.0 if expected_r_px is None else max(3.5, expected_r_px * 0.55)
    r_max = min(46.0, half * 0.45) if expected_r_px is None else min(60.0, expected_r_px * 1.6)
    a_min = np.pi * (r_min ** 2) * 0.65
    a_max = np.pi * (r_max ** 2) * 1.35

    best = None
    best_info = None
    seen = []
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))
    for m in masks:
        m_clean = cv2.morphologyEx(m, cv2.MORPH_OPEN, kernel)
        cnts, _ = cv2.findContours(m_clean, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        for c in cnts:
            area = cv2.contourArea(c)
            if area < a_min or area > a_max:
                continue
            per = cv2.arcLength(c, True)
            if per <= 1e-6:
                continue
            circ = float(4.0 * np.pi * area / (per * per))
            if circ < 0.72:
                continue
            hull = cv2.convexHull(c)
            h_area = cv2.contourArea(hull)
            solidity = float(area / h_area) if h_area > 0 else 0.0
            if solidity < 0.85:
                continue
            (_, _), (bw, bh), _ = cv2.minAreaRect(c)
            if max(bw, bh) <= 0 or min(bw, bh) / max(bw, bh) < 0.84:
                continue
            # EXTENT GATE: a circle has area/(bw*bh) = pi/4 (~0.785); squares (even rounded SMD pads) are >= 0.86
            extent = float(area / (bw * bh)) if (bw * bh) > 0 else 0.0
            if extent < 0.66 or extent > 0.85:
                continue
            mom = cv2.moments(c)
            if mom["m00"] <= 0:
                continue
            ux = float(mom["m10"] / mom["m00"])
            uy = float(mom["m01"] / mom["m00"])
            r_eq = float(np.sqrt(area / np.pi))
            if r_eq < r_min or r_eq > r_max:
                continue
            # Deduplicate nearly identical candidates across threshold levels
            if any(np.hypot(ux - sx, uy - sy) < max(3.0, r_eq * 0.4) and abs(r_eq - sr) < max(2.5, r_eq * 0.3) for sx, sy, sr in seen):
                continue
            seen.append((ux, uy, r_eq))

            # Sample concentric zones: core (rejects vias/holes), solid disc, dark clearance ring
            pad = int(round(r_eq * 2.2)) + 2
            px1, py1 = max(0, int(round(ux)) - pad), max(0, int(round(uy)) - pad)
            px2, py2 = min(rw, int(round(ux)) + pad + 1), min(rh, int(round(uy)) + pad + 1)
            sub = blur[py1:py2, px1:px2]
            sy, sx = np.ogrid[py1:py2, px1:px2]
            rr = np.hypot(sx - ux, sy - uy)
            core = sub[rr <= max(1.8, r_eq * 0.48)]
            disc = sub[rr <= max(2.5, r_eq * 0.74)]
            ring = sub[(rr >= r_eq * 1.32) & (rr <= r_eq * 2.05)]
            if core.size < 4 or disc.size < 8 or ring.size < 12:
                continue
            mean_core = float(core.mean())
            p15_core = float(np.percentile(core, 15))
            mean_disc = float(disc.mean())
            mean_ring = float(np.median(ring))
            contrast = mean_disc - mean_ring
            if contrast < 16.0:
                continue
            # SOLID CORE GATE: vias and through-hole pads have a dark drilled hole in the centre
            if p15_core < mean_ring + 0.35 * contrast or mean_core < mean_ring + 0.55 * contrast:
                continue
            # CLEARANCE RING GATE: most of the annulus around the fiducial must be dark solder mask
            dark_ring_frac = float(np.mean(ring <= mean_ring + 0.45 * contrast))
            if dark_ring_frac < 0.65:
                continue

            gx, gy = x1 + ux, y1 + uy
            dist = float(np.hypot(gx - cx, gy - cy))
            r_pen = 1.0 if expected_r_px is None else 1.0 / (1.0 + abs(r_eq - expected_r_px) / max(3.0, expected_r_px * 0.25))
            # Prefer exact circularity (extent ~ pi/4) and proximity; saturate contrast so glare pads far away cannot beat a real fiducial
            circ_fit = 1.0 / (1.0 + abs(extent - (np.pi / 4.0)) * 18.0)
            core_flat = float(min(1.0, max(0.2, (p15_core - mean_ring) / max(1.0, mean_core - mean_ring))))
            c_sat = min(contrast, 80.0)
            score = c_sat * (circ ** 2) * solidity * dark_ring_frac * circ_fit * core_flat * r_pen / (1.0 + (dist / 55.0) ** 2)
            if best is None or score > best:
                best = score
                best_info = (gx, gy, r_eq, mean_disc, mean_ring, contrast, circ, solidity, dark_ring_frac)

    if best_info is None:
        return {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "kind": "fiducial", "reason": "no_fiducial"}

    gx, gy, r_eq, mean_disc, mean_ring, contrast, circ, solidity, dark_ring_frac = best_info
    full_res = False
    edge_rms_px = None
    if raw is not None and hasattr(raw, "shape") and raw.ndim == 2 and raw.shape[1] > w and raw.shape[0] > h:
        sx = raw.shape[1] / float(w)
        sy = raw.shape[0] / float(h)
        s_avg = 0.5 * (sx + sy)
        rx, ry, rr_fit, rms = _refine_fiducial_subpx(raw, gx * sx, gy * sy, r_eq * s_avg, mean_disc, mean_ring)
        gx, gy, r_eq = rx / sx, ry / sy, rr_fit / s_avg
        full_res = True
        edge_rms_px = round(rms, 3) if rms is not None else None
    else:
        gx, gy, r_eq, rms = _refine_fiducial_subpx(gray, gx, gy, r_eq, mean_disc, mean_ring)
        edge_rms_px = round(rms, 3) if rms is not None else None

    return {
        "detected": True,
        "dx_px": round(float(gx - cx), 3),
        "dy_px": round(float(gy - cy), 3),
        "r_px": round(float(r_eq), 3),
        "kind": "fiducial",
        "full_res": full_res,
        "core_solid": True,
        "score": round(float(best), 2),
        "contrast": round(float(contrast), 1),
        "circularity": round(float(circ), 3),
        "ring_clear": round(float(dark_ring_frac), 3),
        "edge_rms_px": edge_rms_px,
    }


def detect_fiducial_candidates(gray, min_contrast=14.0, r_min=4.0, r_max=38.0, border_px=10):
    """Return ALL solid bright round PCB fiducial candidates in a grayscale preview frame (no centre-distance bias)."""
    h, w = gray.shape[:2]
    if h < 32 or w < 32:
        return []
    blur = cv2.GaussianBlur(gray.astype(np.float32), (3, 3), 0.8)
    bg = cv2.GaussianBlur(blur, (0, 0), 18.0)
    diff = blur - bg
    masks = [(diff >= t).astype(np.uint8) * 255 for t in (12.0, 20.0, 30.0, 44.0, 62.0)]
    _, otsu = cv2.threshold(cv2.GaussianBlur(gray, (5, 5), 1.0), 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)
    masks.append(otsu)

    a_min = np.pi * (r_min ** 2) * 0.65
    a_max = np.pi * (r_max ** 2) * 1.35
    kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (3, 3))
    out = []
    for m in masks:
        mc_img = cv2.morphologyEx(m, cv2.MORPH_OPEN, kernel)
        cnts, _ = cv2.findContours(mc_img, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        for c in cnts:
            area = cv2.contourArea(c)
            if area < a_min or area > a_max:
                continue
            per = cv2.arcLength(c, True)
            if per <= 1e-6:
                continue
            circ = float(4.0 * np.pi * area / (per * per))
            if circ < 0.70:
                continue
            hull = cv2.convexHull(c)
            h_area = cv2.contourArea(hull)
            solidity = float(area / h_area) if h_area > 0 else 0.0
            if solidity < 0.84:
                continue
            (_, _), (bw, bh), _ = cv2.minAreaRect(c)
            if max(bw, bh) <= 0 or min(bw, bh) / max(bw, bh) < 0.82:
                continue
            extent = float(area / (bw * bh))
            if extent < 0.65 or extent > 0.855:
                continue
            mom = cv2.moments(c)
            if mom["m00"] <= 0:
                continue
            ux = float(mom["m10"] / mom["m00"])
            uy = float(mom["m01"] / mom["m00"])
            r_eq = float(np.sqrt(area / np.pi))
            if r_eq < r_min or r_eq > r_max:
                continue
            if ux < border_px or ux > w - border_px or uy < border_px or uy > h - border_px:
                continue
            pad = int(round(r_eq * 2.2)) + 2
            px1, py1 = max(0, int(round(ux)) - pad), max(0, int(round(uy)) - pad)
            px2, py2 = min(w, int(round(ux)) + pad + 1), min(h, int(round(uy)) + pad + 1)
            sub = blur[py1:py2, px1:px2]
            sy, sx = np.ogrid[py1:py2, px1:px2]
            rr = np.hypot(sx - ux, sy - uy)
            core = sub[rr <= max(1.8, r_eq * 0.48)]
            disc = sub[rr <= max(2.5, r_eq * 0.74)]
            ring = sub[(rr >= r_eq * 1.32) & (rr <= r_eq * 2.05)]
            if core.size < 4 or disc.size < 8 or ring.size < 12:
                continue
            mean_core = float(core.mean())
            p15_core = float(np.percentile(core, 15))
            mean_disc = float(disc.mean())
            mean_ring = float(np.median(ring))
            contrast = mean_disc - mean_ring
            if contrast < min_contrast:
                continue
            if p15_core < mean_ring + 0.35 * contrast or mean_core < mean_ring + 0.55 * contrast:
                continue
            dark_ring_frac = float(np.mean(ring <= mean_ring + 0.45 * contrast))
            if dark_ring_frac < 0.62:
                continue
            circ_fit = 1.0 / (1.0 + abs(extent - (np.pi / 4.0)) * 18.0)
            core_flat = float(min(1.0, max(0.2, (p15_core - mean_ring) / max(1.0, mean_core - mean_ring))))
            c_sat = min(contrast, 85.0)
            score = c_sat * (circ ** 2) * solidity * dark_ring_frac * circ_fit * core_flat
            # Deduplicate across thresholds, keeping highest score
            merged = False
            for i, prev in enumerate(out):
                if np.hypot(ux - prev["x"], uy - prev["y"]) < max(4.0, r_eq * 0.5):
                    if score > prev["score"]:
                        out[i] = {"x": ux, "y": uy, "r": r_eq, "score": score, "contrast": contrast, "circ": circ, "ring_clear": dark_ring_frac, "mean_disc": mean_disc, "mean_ring": mean_ring}
                    merged = True
                    break
            if not merged:
                out.append({"x": ux, "y": uy, "r": r_eq, "score": score, "contrast": contrast, "circ": circ, "ring_clear": dark_ring_frac, "mean_disc": mean_disc, "mean_ring": mean_ring})
    out.sort(key=lambda d: d["score"], reverse=True)
    return out


# --- Board-scan mosaic & aligned 4-fiducial finder ---
board_scan = {
    "active": False,
    "x_min": 380.0, "x_max": 620.0, "y_min": 270.0, "y_max": 455.0,
    "ppm": 4.0,
    "cam": {"xx": -18.5, "xy": 0.0, "yx": 0.0, "yy": -18.1},
    "canvas": None,   # uint8 (mh, mw)
    "dist": None,     # float32 (mh, mw) squared px dist to tile centre (for sharp seam blending)
    "tiles": 0,
    "candidates": [], # [{x_mm, y_mm, r_px, score, contrast, hits}]
    "result": None,
}


def _scan_px_to_mm(dx_px, dy_px, gx, gy, cam):
    xx, xy, yx, yy = cam["xx"], cam["xy"], cam["yx"], cam["yy"]
    det = xx * yy - yx * xy
    if abs(det) < 1e-6:
        return gx, gy
    ox = (dx_px * yy - yx * dy_px) / det
    oy = (xx * dy_px - xy * dx_px) / det
    return gx - ox, gy - oy


def _scan_order_rect(pts):
    """Order 4 points as M1(TL), M2(TR), M3(BR), M4(BL) in machine (x, y)."""
    s = sorted(pts, key=lambda p: p["y_mm"])
    top = sorted(s[:2], key=lambda p: p["x_mm"])
    bot = sorted(s[2:], key=lambda p: p["x_mm"])
    return [top[0], top[1], bot[1], bot[0]]


def solve_aligned_fiducials(cands, min_side_mm=12.0, max_tilt_deg=12.0):
    """Find the best axis-aligned/rectangular group of 4 (or fallback 3 / 2) fiducials from scan candidates."""
    pool = sorted(cands, key=lambda c: c["score"] * (1.0 + 0.15 * min(3, c.get("hits", 1) - 1)), reverse=True)[:28]
    n = len(pool)
    best_rect = None
    if n >= 4:
        for i in range(n):
            pi = pool[i]
            for j in range(i + 1, n):
                pj = pool[j]
                if np.hypot(pj["x_mm"] - pi["x_mm"], pj["y_mm"] - pi["y_mm"]) < min_side_mm:
                    continue
                for k in range(j + 1, n):
                    pk = pool[k]
                    for l in range(k + 1, n):
                        pl = pool[l]
                        rs = (pi["r_px"], pj["r_px"], pk["r_px"], pl["r_px"])
                        r_ratio = max(rs) / max(1e-3, min(rs))
                        if r_ratio > 1.48:
                            continue
                        quad = [pi, pj, pk, pl]
                        mx = 0.25 * sum(p["x_mm"] for p in quad)
                        my = 0.25 * sum(p["y_mm"] for p in quad)
                        quad.sort(key=lambda p: np.arctan2(p["y_mm"] - my, p["x_mm"] - mx))
                        vecs = [(quad[(t + 1) % 4]["x_mm"] - quad[t]["x_mm"], quad[(t + 1) % 4]["y_mm"] - quad[t]["y_mm"]) for t in range(4)]
                        lens = [float(np.hypot(vx, vy)) for vx, vy in vecs]
                        if min(lens) < min_side_mm:
                            continue
                        w_avg = 0.5 * (lens[0] + lens[2])
                        h_avg = 0.5 * (lens[1] + lens[3])
                        side_err = max(abs(lens[0] - lens[2]), abs(lens[1] - lens[3]))
                        if side_err > max(2.2, 0.04 * max(w_avg, h_avg)):
                            continue
                        d0 = float(np.hypot(quad[2]["x_mm"] - quad[0]["x_mm"], quad[2]["y_mm"] - quad[0]["y_mm"]))
                        d1 = float(np.hypot(quad[3]["x_mm"] - quad[1]["x_mm"], quad[3]["y_mm"] - quad[1]["y_mm"]))
                        diag_err = abs(d0 - d1)
                        if diag_err > max(2.5, 0.04 * max(d0, d1)):
                            continue
                        max_cos = 0.0
                        for t in range(4):
                            vx1, vy1 = vecs[t]
                            vx2, vy2 = vecs[(t + 1) % 4]
                            cval = abs((vx1 * vx2 + vy1 * vy2) / (lens[t] * lens[(t + 1) % 4]))
                            if cval > max_cos:
                                max_cos = cval
                        if max_cos > 0.075:  # ~4.3 deg from 90 deg
                            continue
                        # Smallest tilt relative to machine X/Y axes
                        ang = abs(np.degrees(np.arctan2(vecs[0][1], vecs[0][0]))) % 90.0
                        tilt = min(ang, 90.0 - ang)
                        if tilt > max_tilt_deg:
                            continue
                        rect_err = side_err + diag_err + max_cos * 20.0
                        q_sum = sum(p["score"] for p in quad)
                        rank = q_sum / ((1.0 + rect_err * 2.5) * (1.0 + tilt * 0.15) * (1.0 + (r_ratio - 1.0) * 6.0))
                        if best_rect is None or rank > best_rect["rank"]:
                            ordered = _scan_order_rect(quad)
                            best_rect = {
                                "kind": "rect4",
                                "rank": rank,
                                "marks": [{"x_mm": round(p["x_mm"], 3), "y_mm": round(p["y_mm"], 3), "r_px": round(p["r_px"], 2), "score": round(p["score"], 1)} for p in ordered],
                                "width_mm": round(float(np.hypot(ordered[1]["x_mm"] - ordered[0]["x_mm"], ordered[1]["y_mm"] - ordered[0]["y_mm"])), 2),
                                "height_mm": round(float(np.hypot(ordered[3]["x_mm"] - ordered[0]["x_mm"], ordered[3]["y_mm"] - ordered[0]["y_mm"])), 2),
                                "tilt_deg": round(float(tilt), 2),
                                "rect_err_mm": round(float(max(side_err, diag_err)), 2),
                            }
    if best_rect is not None:
        return best_rect

    # Fallback: best 3-point right-angle corner (and predict missing 4th corner)
    best_tri = None
    if n >= 3:
        for i in range(n):
            for j in range(n):
                if j == i:
                    continue
                for k in range(j + 1, n):
                    if k == i:
                        continue
                    pa, pb, pc = pool[i], pool[j], pool[k]
                    rs = (pa["r_px"], pb["r_px"], pc["r_px"])
                    if max(rs) / max(1e-3, min(rs)) > 1.45:
                        continue
                    v1x, v1y = pb["x_mm"] - pa["x_mm"], pb["y_mm"] - pa["y_mm"]
                    v2x, v2y = pc["x_mm"] - pa["x_mm"], pc["y_mm"] - pa["y_mm"]
                    l1, l2 = float(np.hypot(v1x, v1y)), float(np.hypot(v2x, v2y))
                    if l1 < min_side_mm or l2 < min_side_mm:
                        continue
                    cval = abs((v1x * v2x + v1y * v2y) / (l1 * l2))
                    if cval > 0.065:
                        continue
                    ang = abs(np.degrees(np.arctan2(v1y, v1x))) % 90.0
                    tilt = min(ang, 90.0 - ang)
                    if tilt > max_tilt_deg:
                        continue
                    rank = (pa["score"] + pb["score"] + pc["score"]) / (1.0 + cval * 40.0 + tilt * 0.2)
                    if best_tri is None or rank > best_tri["rank"]:
                        pred4 = {"x_mm": round(pb["x_mm"] + pc["x_mm"] - pa["x_mm"], 3), "y_mm": round(pb["y_mm"] + pc["y_mm"] - pa["y_mm"], 3), "r_px": round(pa["r_px"], 2), "score": 0.0, "predicted": True}
                        best_tri = {
                            "kind": "triple3",
                            "rank": rank,
                            "marks": _scan_order_rect([{"x_mm": round(p["x_mm"], 3), "y_mm": round(p["y_mm"], 3), "r_px": round(p["r_px"], 2), "score": round(p["score"], 1)} for p in (pa, pb, pc)] + [pred4]),
                            "width_mm": round(max(l1, l2), 2), "height_mm": round(min(l1, l2), 2),
                            "tilt_deg": round(float(tilt), 2), "rect_err_mm": None,
                        }
    if best_tri is not None:
        return best_tri

    # Fallback: best 2-point axis-aligned or same-radius pair
    best_pair = None
    for i in range(n):
        for j in range(i + 1, n):
            pa, pb = pool[i], pool[j]
            if max(pa["r_px"], pb["r_px"]) / max(1e-3, min(pa["r_px"], pb["r_px"])) > 1.4:
                continue
            d = float(np.hypot(pb["x_mm"] - pa["x_mm"], pb["y_mm"] - pa["y_mm"]))
            if d < 15.0:
                continue
            rank = (pa["score"] + pb["score"]) * min(2.0, d / 40.0)
            if best_pair is None or rank > best_pair["rank"]:
                best_pair = {
                    "kind": "pair2",
                    "rank": rank,
                    "marks": [{"x_mm": round(p["x_mm"], 3), "y_mm": round(p["y_mm"], 3), "r_px": round(p["r_px"], 2), "score": round(p["score"], 1)} for p in (pa, pb)],
                    "width_mm": round(d, 2), "height_mm": 0.0, "tilt_deg": 0.0, "rect_err_mm": None,
                }
    if best_pair is not None:
        return best_pair
    return {"kind": "none", "rank": 0.0, "marks": [], "width_mm": 0.0, "height_mm": 0.0, "tilt_deg": 0.0, "rect_err_mm": None}


# --- Bottom-camera live single-frame part angle & offset detector ---
# Uses vision_core.measure_chip for 0201/0402/0603, dual-terminal weighted centroids for larger chips
# (0805/1206/1210/SOD-123/IND-5x5), and Scharr mod-90 gradient-orientation refinement + minAreaRect for
# multi-pin ICs (SOT-23/SOIC-8/QFN/LCC/auto). Maps angles through J^-1 into machine degrees.
bottom_part_last = {"jpg": None, "t": 0.0, "res": None}

PART_PKGS_CHIP2 = {
    "0805": {"L": 2.00, "W": 1.25, "term": 0.40, "sym": 180},
    "1206": {"L": 3.20, "W": 1.60, "term": 0.50, "sym": 180},
    "1210": {"L": 3.20, "W": 2.50, "term": 0.50, "sym": 180},
    "SOD-123": {"L": 2.70, "W": 1.60, "term": 0.55, "sym": 180},
    "IND-5X5": {"L": 5.00, "W": 5.00, "term": 1.20, "sym": 180},
}

PART_PKGS_MAX_MM = {
    "SOT-23": 3.4, "SOIC-8": 7.0, "QFN": 10.0, "IC": 22.0, "LCC": 22.0, "AUTO": 24.0,
}


def _norm_part_pkg(raw):
    s = str(raw or "auto").strip().upper()
    if s in ("", "AUTO"):
        return "AUTO"
    for k in ("0201", "0402", "0603", "0805", "1206", "1210", "SOD-123", "SOT-23", "SOIC-8", "IND-5X5"):
        if k in s:
            return k
    if "SOD123" in s:
        return "SOD-123"
    if "SOT23" in s:
        return "SOT-23"
    if "SOIC" in s or "SOP" in s or "DDA" in s:
        return "SOIC-8"
    if "QFN" in s or "QFP" in s:
        return "QFN"
    if "EC800" in s or "LTE" in s or "LCC" in s or "LGA" in s:
        return "LCC"
    if "IND" in s:
        return "IND-5X5"
    return "AUTO"


def _wrap_deg(deg, period):
    h = 0.5 * period
    r = ((deg + h) % period) - h
    return h if abs(r + h) < 1e-9 else r


def _img_angle_to_mach(theta_img_deg, J):
    if "vcore" in globals() and vcore is not None:
        return float(vcore.image_angle_to_machine(theta_img_deg, J))
    t = math.radians(theta_img_deg)
    v = np.linalg.inv(J) @ np.array([math.cos(t), math.sin(t)], dtype=np.float64)
    return math.degrees(math.atan2(v[1], v[0]))


def _refine_angle_scharr90(sub_u8, mask_u8, J=None):
    """Return (theta_mod90_deg, resultant_r4) via 4th-harmonic circular mean of Sobel-5x5 edge tangents.
    When J (px/mm, u = J x) is passed, gradients are mapped to machine space (grad_x = J^T grad_u) so camera
    aspect/shear does not bias 90-deg edges, and the returned angle is already in machine degrees mod 90."""
    gf = cv2.GaussianBlur(sub_u8.astype(np.float32), (5, 5), 1.25)
    gx = cv2.Sobel(gf, cv2.CV_32F, 1, 0, ksize=5)
    gy = cv2.Sobel(gf, cv2.CV_32F, 0, 1, ksize=5)
    mag = np.hypot(gx, gy)
    sel = (mask_u8 > 0) & (mag > 0)
    if int(np.count_nonzero(sel)) < 24:
        return None, 0.0
    m = mag[sel]
    m_thr = float(np.percentile(m, 55))
    keep = m >= max(8.0, m_thr)
    if int(np.count_nonzero(keep)) < 16:
        return None, 0.0
    gxs = gx[sel][keep].astype(np.float64)
    gys = gy[sel][keep].astype(np.float64)
    if J is not None:
        gxm = J[0, 0] * gxs + J[1, 0] * gys
        gym = J[0, 1] * gxs + J[1, 1] * gys
        ang = np.arctan2(-gxm, gym)
    else:
        ang = np.arctan2(-gxs, gys)
    w = m[keep].astype(np.float64) ** 2.0
    ws = float(w.sum())
    if ws <= 1e-9:
        return None, 0.0
    c4 = float(np.dot(w, np.cos(4.0 * ang)))
    s4 = float(np.dot(w, np.sin(4.0 * ang)))
    r4 = math.hypot(c4, s4) / ws
    theta = (0.25 * math.degrees(math.atan2(s4, c4))) % 90.0
    return float(theta), float(r4)


def _render_bottom_part_overlay(gray, res, box_pts=None):
    vis = cv2.cvtColor(gray, cv2.COLOR_GRAY2BGR)
    h, w = vis.shape[:2]
    # Scale down slightly for fast crisp UI preview if raw 1280x1024
    sc = 640.0 / max(1, w) if w > 720 else 1.0
    if sc < 1.0:
        vis = cv2.resize(vis, (int(round(w * sc)), int(round(h * sc))), interpolation=cv2.INTER_AREA)
    vh, vw = vis.shape[:2]
    cv2.drawMarker(vis, (vw // 2, vh // 2), (60, 60, 230), cv2.MARKER_CROSS, 22, 1)
    if res.get("detected"):
        if box_pts is not None:
            bp = np.round(np.asarray(box_pts, dtype=np.float64) * sc).astype(np.int32)
            cv2.polylines(vis, [bp], True, (80, 255, 80), 2)
        cu, cv_ = int(round(res["u_px"] * sc)), int(round(res["v_px"] * sc))
        cv2.drawMarker(vis, (cu, cv_), (0, 230, 255), cv2.MARKER_TILTED_CROSS, 16, 2)
        th = math.radians(res["theta_img_deg"])
        ax = max(24, int(round(res.get("len_px", 40) * 0.65 * sc)))
        p1 = (int(round(cu - ax * math.cos(th))), int(round(cv_ - ax * math.sin(th))))
        p2 = (int(round(cu + ax * math.cos(th))), int(round(cv_ + ax * math.sin(th))))
        cv2.arrowedLine(vis, p1, p2, (255, 220, 40), 2, tipLength=0.18)
        txt = f"{res['pkg']} | th={res['theta_deg']:+.2f} dth={res['delta_deg']:+.2f} | dX={res['dx_mm']:+.3f} dY={res['dy_mm']:+.3f}mm | {res['len_mm']:.2f}x{res['wid_mm']:.2f} ({res['method']})"
        col = (120, 255, 140)
    else:
        txt = f"NO PART ({res.get('pkg','AUTO')}): {res.get('reason','not_found')}"
        col = (100, 180, 255)
    cv2.rectangle(vis, (0, 0), (vw, 26), (12, 16, 22), -1)
    cv2.putText(vis, txt, (8, 18), cv2.FONT_HERSHEY_SIMPLEX, 0.44, col, 1, cv2.LINE_AA)
    ok, jpg = cv2.imencode(".jpg", vis, [int(cv2.IMWRITE_JPEG_QUALITY), 88])
    return jpg.tobytes() if ok else None


def detect_bottom_part_angle(gray, J_px_per_mm, pkg="auto", near_px=None, roi_px=None, target_deg=0.0, k_r=17.778, render=True):
    """Detect part centre, orientation (machine deg), size (mm) and place correction from a single bottom frame."""
    if gray is None or gray.ndim != 2:
        return {"detected": False, "reason": "no_frame", "pkg": str(pkg)}, None
    h, w = gray.shape[:2]
    pk = _norm_part_pkg(pkg)
    J = np.asarray(J_px_per_mm, dtype=np.float64).reshape(2, 2)
    det = abs(float(J[0, 0] * J[1, 1] - J[0, 1] * J[1, 0]))
    if det < 1.0:
        return {"detected": False, "reason": "bad_jacobian", "pkg": pk}, None
    Ji = np.linalg.inv(J)
    ppm = math.sqrt(det)
    near = (w * 0.5, h * 0.5) if near_px is None else (float(near_px[0]), float(near_px[1]))

    def _finish(cu, cv_, theta_img, len_mm, wid_mm, sym, method, conf, box_pts=None):
        th_m = _wrap_deg(_img_angle_to_mach(theta_img, J), sym)
        v_mm = Ji @ np.array([cu - w * 0.5, cv_ - h * 0.5], dtype=np.float64)
        delta = _wrap_deg(float(target_deg) - th_m, sym)
        kr = float(k_r) if (math.isfinite(float(k_r)) and abs(float(k_r)) > 1e-6) else 17.778
        steps = int(round(delta * kr))
        act = steps / kr
        ra = math.radians(act)
        ca, sa = math.cos(ra), math.sin(ra)
        g_add = np.array([-(ca * v_mm[0] - sa * v_mm[1]), -(sa * v_mm[0] + ca * v_mm[1])], dtype=np.float64)
        res = {
            "detected": True, "reason": None, "pkg": pk, "method": method, "symmetry_deg": int(sym),
            "u_px": round(float(cu), 2), "v_px": round(float(cv_), 2),
            "dx_px": round(float(cu - w * 0.5), 2), "dy_px": round(float(cv_ - h * 0.5), 2),
            "dx_mm": round(float(v_mm[0]), 4), "dy_mm": round(float(v_mm[1]), 4),
            "theta_img_deg": round(float(theta_img), 3),
            "theta_deg": round(float(th_m), 3),
            "target_deg": round(float(target_deg), 3),
            "delta_deg": round(float(delta), 3),
            "r_steps": int(steps),
            "rotate_deg_actual": round(float(act), 3),
            "gantry_add_x_mm": round(float(g_add[0]), 4),
            "gantry_add_y_mm": round(float(g_add[1]), 4),
            "len_mm": round(float(len_mm), 3), "wid_mm": round(float(wid_mm), 3),
            "len_px": round(float(len_mm * ppm), 1),
            "confidence": round(float(conf), 2),
            "image_w": int(w), "image_h": int(h), "ppm": round(float(ppm), 2),
        }
        jpg = _render_bottom_part_overlay(gray, res, box_pts) if render else None
        return res, jpg

    # 1. Delegate 0201/0402/0603 to vision_core.measure_chip for exact sub-pixel terminal-edge fit
    if pk in ("0201", "0402", "0603") and "vcore" in globals() and vcore is not None:
        try:
            mc = vcore.measure_chip(gray, near, J, pk)
            if mc and mc.get("ok"):
                cu, cv_ = float(mc["u"]), float(mc["v"])
                th_i = float(mc["theta_img_deg"])
                lm, wm = float(mc["len_mm"]), float(mc["wid_mm"])
                rect = ((cu, cv_), (lm * ppm, wm * ppm), th_i)
                return _finish(cu, cv_, th_i, lm, wm, 180, "chip_subpx", 0.96, cv2.boxPoints(rect))
        except Exception:
            pass

    # 2. Crop ROI around near_px
    if roi_px is not None and roi_px > 20:
        half = int(round(roi_px))
    elif pk in PART_PKGS_CHIP2:
        half = int(round(max(2.4, PART_PKGS_CHIP2[pk]["L"] * 1.35) * ppm))
    elif pk in ("0201", "0402", "0603"):
        half = int(round(1.6 * ppm))
    else:
        half = int(round(min(PART_PKGS_MAX_MM.get(pk, 20.0) * 0.72 * ppm, min(w, h) * 0.46)))
    half = max(32, min(half, min(w, h) // 2 - 2))
    xa, ya = max(0, int(round(near[0])) - half), max(0, int(round(near[1])) - half)
    xb, yb = min(w, int(round(near[0])) + half), min(h, int(round(near[1])) + half)
    sub = gray[ya:yb, xa:xb]
    rh, rw = sub.shape[:2]
    if rh < 16 or rw < 16:
        res = {"detected": False, "reason": "roi_too_small", "pkg": pk}
        return res, (_render_bottom_part_overlay(gray, res) if render else None)

    blur = cv2.GaussianBlur(sub, (3, 3), 0.8)
    bg = float(np.percentile(blur, 25))
    hi = float(np.percentile(blur, 99.99))
    span = hi - bg
    if span < 18.0:
        res = {"detected": False, "reason": "low_contrast", "pkg": pk, "span": round(span, 1)}
        return res, (_render_bottom_part_overlay(gray, res) if render else None)

    # 3. Dual-terminal weighted-centroid pair for 0805/1206/1210/SOD-123/IND-5x5
    if pk in PART_PKGS_CHIP2:
        spec = PART_PKGS_CHIP2[pk]
        exp_sep = spec["L"] - spec["term"]
        exp_area = spec["term"] * spec["W"] * det
        sf = sub.astype(np.float32) - bg
        for frac in (0.55, 0.72, 0.40):
            bw = (blur >= bg + frac * span).astype(np.uint8)
            nl, lab, stats, _ = cv2.connectedComponentsWithStats(bw, connectivity=8)
            blobs = []
            for k in range(1, nl):
                x, y, bw_, bh_, area = stats[k]
                if x <= 1 or y <= 1 or x + bw_ >= rw - 1 or y + bh_ >= rh - 1:
                    continue
                if area < max(6.0, 0.22 * exp_area) or area > 4.2 * exp_area:
                    continue
                roi_w = np.clip(sf[y:y + bh_, x:x + bw_], 0.0, None) * (lab[y:y + bh_, x:x + bw_] == k)
                ws = float(roi_w.sum())
                if ws <= 0:
                    continue
                yy, xx = np.mgrid[y:y + bh_, x:x + bw_]
                ux = float((roi_w * xx).sum() / ws) + xa
                uy = float((roi_w * yy).sum() / ws) + ya
                blobs.append({"u": ux, "v": uy, "area": float(area), "w": ws})
            best_p = None
            for i in range(len(blobs)):
                for j in range(i + 1, len(blobs)):
                    a, b = blobs[i], blobs[j]
                    ar = min(a["area"], b["area"]) / max(a["area"], b["area"])
                    if ar < 0.35:
                        continue
                    dmm = Ji @ np.array([b["u"] - a["u"], b["v"] - a["v"]], dtype=np.float64)
                    sep = float(np.hypot(dmm[0], dmm[1]))
                    if abs(sep - exp_sep) > 0.35 * exp_sep:
                        continue
                    sc = ar * (1.0 / (1.0 + abs(sep - exp_sep) / max(0.1, exp_sep))) * (a["w"] + b["w"])
                    if best_p is None or sc > best_p[0]:
                        best_p = (sc, a, b, sep, ar)
            if best_p is not None:
                _, a, b, sep, ar = best_p
                cu, cv_ = 0.5 * (a["u"] + b["u"]), 0.5 * (a["v"] + b["v"])
                th_i = math.degrees(math.atan2(b["v"] - a["v"], b["u"] - a["u"]))
                lm = sep + spec["term"]
                wm = spec["W"]
                rect = ((cu, cv_), (lm * ppm, wm * ppm), th_i)
                return _finish(cu, cv_, th_i, lm, wm, spec["sym"], "chip2_pair", min(0.95, 0.72 + 0.23 * ar), cv2.boxPoints(rect))

    # 4. General multi-pin / rectangular IC / auto detector (Scharr mod-90 + minAreaRect)
    t_val = bg + 0.42 * span
    bw = (blur >= t_val).astype(np.uint8) * 255
    bw = cv2.morphologyEx(bw, cv2.MORPH_OPEN, np.ones((3, 3), np.uint8))
    nl, lab, stats, cents = cv2.connectedComponentsWithStats(bw, connectivity=8)
    rcx, rcy = rw * 0.5, rh * 0.5
    max_r = 0.46 * min(rw, rh)
    keep_mask = np.zeros_like(bw)
    kept_blobs = 0
    for k in range(1, nl):
        x, y, bw_, bh_, area = stats[k]
        if area < 8 or x <= 1 or y <= 1 or x + bw_ >= rw - 1 or y + bh_ >= rh - 1:
            continue
        if math.hypot(cents[k][0] - rcx, cents[k][1] - rcy) > max_r:
            continue
        keep_mask[lab == k] = 255
        kept_blobs += 1
    pts_yx = np.column_stack(np.where(keep_mask > 0))
    if kept_blobs == 0 or pts_yx.shape[0] < 24:
        res = {"detected": False, "reason": "no_part_blobs", "pkg": pk}
        return res, (_render_bottom_part_overlay(gray, res) if render else None)
    pts_xy = pts_yx[:, ::-1].astype(np.float32)
    rect = cv2.minAreaRect(pts_xy)
    (mx, my), (rw_p, rh_p), r_ang = rect
    if rw_p < rh_p:
        long_p, short_p = rh_p, rw_p
        theta_coarse = (r_ang + 90.0) % 180.0
    else:
        long_p, short_p = rw_p, rh_p
        theta_coarse = r_ang % 180.0
    len_mm, wid_mm = long_p / ppm, short_p / ppm
    if len_mm < 0.35 or len_mm > 35.0:
        res = {"detected": False, "reason": "size_out_of_range", "pkg": pk, "len_mm": round(len_mm, 2)}
        return res, (_render_bottom_part_overlay(gray, res) if render else None)

    th_m90, r4 = _refine_angle_scharr90(sub, cv2.dilate(keep_mask, np.ones((7, 7), np.uint8)), J=J)
    if th_m90 is None or r4 < 0.35:
        res = {"detected": False, "reason": "isotropic_or_empty_tip", "pkg": pk, "anisotropy": round(float(r4), 3)}
        return res, (_render_bottom_part_overlay(gray, res) if render else None)
    # Convert refined machine angle mod 90 back to image angle via J (so minAreaRect snapping & overlay use exact image axis)
    th_coarse_m = _img_angle_to_mach(theta_coarse, J)
    th_m = min((th_m90, th_m90 + 90.0), key=lambda c: abs(_wrap_deg(c - th_coarse_m, 180.0)))
    tmr = math.radians(th_m)
    iv = J @ np.array([math.cos(tmr), math.sin(tmr)], dtype=np.float64)
    th_i = math.degrees(math.atan2(iv[1], iv[0]))
    # Recompute exact bounding box in the refined orientation frame (removes discrete minAreaRect jitter)
    tr = math.radians(th_i)
    ct, st_ = math.cos(tr), math.sin(tr)
    du = pts_xy[:, 0] - mx
    dv = pts_xy[:, 1] - my
    pu = du * ct + dv * st_
    pv = -du * st_ + dv * ct
    cu_s = mx + 0.5 * (float(pu.min() + pu.max())) * ct - 0.5 * (float(pv.min() + pv.max())) * st_
    cv_s = my + 0.5 * (float(pu.min() + pu.max())) * st_ + 0.5 * (float(pv.min() + pv.max())) * ct
    long_p2 = float(pu.max() - pu.min())
    short_p2 = float(pv.max() - pv.min())
    if short_p2 > long_p2:
        long_p2, short_p2 = short_p2, long_p2
        th_i = (th_i + 90.0) % 180.0
    # In AUTO mode, if exactly 2 similar terminals are present, weighted centroids give exact axis
    if kept_blobs == 2 and pk == "AUTO":
        b_info = []
        sf = sub.astype(np.float32) - bg
        for k in range(1, nl):
            if np.any(keep_mask & (lab == k)):
                x, y, bw_, bh_, area = stats[k]
                rw_ = np.clip(sf[y:y + bh_, x:x + bw_], 0.0, None) * (lab[y:y + bh_, x:x + bw_] == k)
                ws_ = float(rw_.sum())
                if ws_ > 0:
                    yy_, xx_ = np.mgrid[y:y + bh_, x:x + bw_]
                    b_info.append((float((rw_ * xx_).sum() / ws_) + xa, float((rw_ * yy_).sum() / ws_) + ya, float(area)))
        if len(b_info) == 2 and min(b_info[0][2], b_info[1][2]) / max(b_info[0][2], b_info[1][2]) >= 0.45:
            cu = 0.5 * (b_info[0][0] + b_info[1][0])
            cv_ = 0.5 * (b_info[0][1] + b_info[1][1])
            th_i = math.degrees(math.atan2(b_info[1][1] - b_info[0][1], b_info[1][0] - b_info[0][0]))
            len_mm, wid_mm = long_p2 / ppm, short_p2 / ppm
            box = cv2.boxPoints(((cu, cv_), (long_p2, short_p2), th_i))
            return _finish(cu, cv_, th_i, len_mm, wid_mm, 180, "auto_chip2", min(0.95, 0.65 + 0.30 * r4), box)
    len_mm, wid_mm = long_p2 / ppm, short_p2 / ppm
    sym = 90 if (pk == "QFN" or (len_mm / max(1e-3, wid_mm) < 1.10)) else 180
    cu, cv_ = cu_s + xa, cv_s + ya
    box = cv2.boxPoints(((cu, cv_), (long_p2, short_p2), th_i))
    conf = min(0.96, 0.45 + 0.52 * r4)
    return _finish(cu, cv_, th_i, len_mm, wid_mm, sym, "rect_sobel4", conf, box)


def detect_round_mark(gray):
    h, w = gray.shape[:2]
    cx, cy = w / 2.0, h / 2.0
    blur = cv2.GaussianBlur(gray, (9, 9), 2)
    best = None
    circles = cv2.HoughCircles(blur, cv2.HOUGH_GRADIENT, dp=1.2, minDist=30,
                               param1=100, param2=35, minRadius=6, maxRadius=int(min(w, h) * 0.35))
    if circles is not None:
        for x, y, r in circles[0]:
            d = (x - cx) ** 2 + (y - cy) ** 2
            if best is None or d < best[3]:
                best = (float(x), float(y), float(r), d)
    if best is None:
        # Fallback: the roundest high-contrast blob, by Otsu threshold in both polarities.
        for inv in (cv2.THRESH_BINARY, cv2.THRESH_BINARY_INV):
            _, th = cv2.threshold(blur, 0, 255, inv | cv2.THRESH_OTSU)
            cnts, _ = cv2.findContours(th, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
            for c in cnts:
                a = cv2.contourArea(c)
                if a < 100 or a > w * h * 0.3:
                    continue
                per = cv2.arcLength(c, True)
                if per == 0 or 4 * np.pi * a / (per * per) < 0.75:
                    continue
                (x, y), r = cv2.minEnclosingCircle(c)
                d = (x - cx) ** 2 + (y - cy) ** 2
                if best is None or d < best[3]:
                    best = (float(x), float(y), float(r), d)
    if best is None:
        return {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0}
    return {"detected": True, "dx_px": round(best[0] - cx, 2), "dy_px": round(best[1] - cy, 2), "r_px": round(best[2], 2)}

def send_udp(ip, port, cmd):
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.sendto(cmd.encode('ascii'), (ip, port))
        sock.close()
        return True
    except Exception as ex:
        print(f"UDP Error {ip}:{port} {cmd} - {ex}")
        return False

def set_camera_light(target, state_on):
    if target in ("upper", "top", "both"):
        # Head board upper LED is active-low (1025k=ON, 1025q=OFF), matching 001k/001q valves (verified live 2026-12-16).
        cmd = "1025k" if state_on else "1025q"
        send_udp(HEAD_IP, HEAD_PORT, cmd)
        camera_state["top"]["light"] = state_on
    if target in ("lower", "bottom", "both"):
        cmd = "10190k" if state_on else "10190q"
        send_udp(GANTRY_IP, GANTRY_PORT, cmd)
        camera_state["bottom"]["light"] = state_on

# =======================================================================================
# Raw frames for measurement (plan0201: the /api/v2 endpoints)
# =======================================================================================
# Everything above this point that looks at an image looks at the PREVIEW: downscaled
# (960x640 / 640x512), with the operator's contrast and brightness applied, and overwritten
# every frame whether anybody looked at it or not. A measurement needs the opposite on every
# count:
#   * the FULL-RESOLUTION RAW frame, taken before convertScaleAbs, so a slider moved for a
#     better view never moves a measured centre;
#   * a frame whose exposure BEGAN AFTER the request, so a gantry that has just stopped is not
#     measured from an image taken while it was still on its way;
#   * the frame's identity - sequence number, device frame number, size, pixel format, and the
#     serial of the camera it came from - so a result can name the image it was taken from and
#     refuse an image it cannot decode or a camera it was not calibrated with.
# FrameSlot provides the first two; _frame_meta and _dev_serial the third.
#
# WARNING What is NOT claimed here:
#   * "Fresh" means the exposure began after the request reached THIS service. It does not
#     mean the machine had stopped: the head board acknowledges neither Z nor R, so the page
#     waits a fixed time after those and the measurement then requires the image to be steady
#     over several frames (not_settled).
#   * Even that holds only while the grab loop keeps up with the camera. Frames are counted when
#     the SDK HANDS them over; a frame the SDK had queued (its image node count is not set
#     here) was exposed before it was handed over, so a backlog deeper than `skip` frames would
#     pass an old image as fresh. Nothing here measures the backlog: the settle check - several
#     frames that must agree - is what catches an image taken while the gantry was still moving.
#   * The SDK field names read here (MV_FRAME_OUT_INFO_EX nFrameNum, nHostTimeStamp,
#     enPixelType, nFrameLen; MV_CC_DEVICE_INFO SpecialInfo.stGigEInfo / stUsb3VInfo
#     .chSerialNumber) are inferred from the MVS Python samples, not checked against the
#     MvImport on the machine PC. Each is read on its own and reports None - "unknown" - when it
#     is missing; nothing here can raise in the grab thread and take the live preview down.
#   * Nothing here moves or stops the machine. A measurement feeds a correction the page then
#     applies with the standing residuals: a single-channel E-stop that needs a person, no
#     external device monitoring, no guard interlock, nothing that detects Y1/Y2 racking, and
#     travel limits that exist only as a host-side check.

PIXEL_MONO8 = 0x01080001    # PixelType_Gvsp_Mono8 (GenICam PFNC): the only format decoded here


class FrameSlot:
    """The raw frames of one camera, handed from its grab thread to the HTTP threads.

    The grab thread calls publish() for every frame with the raw image and its metadata.
    publish() is a counter increment unless a request is waiting in fresh(): only then is the
    image copied (what the grab loop hands in is a view into the SDK buffer that the next grab
    overwrites), so a camera nobody measures costs nothing extra.

    fresh(n, skip) returns n frames the SDK handed over after the call: the frame that was in
    flight when the request arrived is dropped (skip=1), so the first frame returned has
    seq >= seq_at_request + 2 (plan0201 section 3). Their exposure began after the call only
    while the grab loop keeps up with the camera - see the WARNING above.

    It returns None - camera_stale - when no frame is DELIVERED within `timeout` seconds of the
    call or of the previous delivered frame. A slow camera (long exposure) is therefore not
    mistaken for a dead one, however many frames are asked for. A frame that arrives but cannot
    be copied (publish records the fault) is no frame: it does not restart the clock, so a copy
    that keeps failing ends the request as camera_stale instead of holding it for as long as
    the camera keeps sending. The wait is bounded: at most n + skip + 1 deliveries can each
    restart the clock.
    """

    KEEP = 8    # frames held while someone waits; fresh() never asks for more than this

    def __init__(self):
        self.cond = threading.Condition()
        self.seq = 0            # frames published so far (survives reconnects)
        self.delivered = 0      # frames copied and handed to waiters so far
        self.want = 0           # requests waiting in fresh()
        self.frames = []        # (seq, image copy, meta), only while want > 0
        self.t_last = None      # time.monotonic() of the last publish
        self.meta = {}          # metadata of the last frame published
        self.fault = None       # the last exception the grab thread's hook swallowed

    def publish(self, img, meta):
        t = time.monotonic()
        with self.cond:
            self.seq += 1
            seq = self.seq
            meta = dict(meta, seq=seq, t=t)
            self.t_last = t
            self.meta = meta
            wanted = self.want > 0
            if not wanted:
                # Wake nobody, copy nothing. A waiter that registers after this point asked
                # for a later frame anyway (its first seq is this one + 2).
                return
        try:
            frame = img.copy()  # outside the lock: the HTTP threads are not held up by it
        except Exception as e:
            # A 6 MB copy can fail (MemoryError). The frame is then not delivered - it does not
            # restart a waiter's clock - and the fault is recorded, never raised: the grab
            # thread must keep the preview running.
            self.fault = f"{type(e).__name__}: {e}"
            return
        with self.cond:
            if self.want > 0:
                self.frames.append((seq, frame, meta))
                del self.frames[:-self.KEEP]
                self.delivered += 1
            self.cond.notify_all()

    def fresh(self, n=1, skip=1, timeout=1.5):
        n = max(1, min(int(n), self.KEEP))
        with self.cond:
            first = self.seq + 1 + int(skip)
            self.want += 1

            def enough():
                return sum(1 for f in self.frames if f[0] >= first) >= n

            try:
                while not enough():
                    # Wait for the frames, or for any newer DELIVERED frame: each delivery
                    # restarts the clock. A frame counted in seq whose copy failed never is,
                    # so it cannot keep this wait alive.
                    seen = self.delivered
                    if not self.cond.wait_for(lambda: enough() or self.delivered > seen, timeout):
                        return None
                return [f for f in self.frames if f[0] >= first][:n]
            finally:
                self.want -= 1
                if not self.want:
                    self.frames = []

    def snapshot(self):
        """(seq, t_last, meta of the last frame), read together."""
        with self.cond:
            return self.seq, self.t_last, dict(self.meta)


frame_slots = {"top": FrameSlot(), "bottom": FrameSlot()}


def _frame_meta(frame_info, w, h, cam_key, serial=None):
    """What a measurement needs to know about one grabbed frame. Never raises.

    Mono8 holds when the SDK says PixelType_Gvsp_Mono8; when the pixel type field is absent,
    when the frame is exactly w*h bytes long; when both are absent it is None - unknown - and
    the v2 endpoints refuse the frame (pixel_format) rather than decode bytes they cannot vouch
    for. The grab loop reads w*h bytes whatever the format, so a Mono10/12 frame read as Mono8 is
    a garbage image that would still "measure". `serial` is the serial of the camera the grab
    loop opened (None = could not be read), carried by every frame so a frame names its camera."""
    def field(name):
        try:
            return int(getattr(frame_info, name))
        except Exception:
            return None

    meta = {"cam": cam_key, "serial": serial, "w": None, "h": None, "frame_num": field("nFrameNum"),
            "host_ts": field("nHostTimeStamp"), "pixel_type": field("enPixelType"),
            "frame_len": field("nFrameLen"), "exposure": None, "gain": None, "mono8": None}
    try:
        meta["w"], meta["h"] = int(w), int(h)
        st = cam_settings.get(cam_key) or {}
        meta["exposure"], meta["gain"] = st.get("exposure"), st.get("gain")
        if meta["pixel_type"] is not None:
            meta["mono8"] = meta["pixel_type"] == PIXEL_MONO8
        elif meta["frame_len"] is not None:
            meta["mono8"] = meta["frame_len"] == meta["w"] * meta["h"]
    except Exception:
        pass
    return meta


def _dev_serial(stDevInfo, dev_type):
    """The camera's serial number from its enumeration record, or None when it cannot be read.

    GigE: SpecialInfo.stGigEInfo.chSerialNumber; USB3: SpecialInfo.stUsb3VInfo.chSerialNumber;
    both NUL-terminated byte arrays (names from the MVS samples, inferred - see the WARNING
    above). A serial that cannot be read is None, never a guess: the identity check then has
    nothing to compare and says so."""
    try:
        special = stDevInfo.SpecialInfo
        info = special.stGigEInfo if dev_type == MV_GIGE_DEVICE else special.stUsb3VInfo
        raw = info.chSerialNumber
        chars = []
        for c in raw:
            c = ord(c) if isinstance(c, (str, bytes)) else int(c)
            if c == 0:
                break
            chars.append(chr(c))
        serial = "".join(chars).strip()
        return serial or None
    except Exception:
        return None


class CameraWorker(threading.Thread):
    def __init__(self, dev_type, cam_key, index):
        super().__init__(daemon=True)
        self.dev_type = dev_type
        self.cam_key = cam_key
        self.index = index
        self.running = True

    def run(self):
        while self.running:
            try:
                self.capture_loop()
            except Exception as e:
                print(f"[{self.cam_key}] Exception: {e}")
                camera_state[self.cam_key]["online"] = False
                time.sleep(2)

    def capture_loop(self):
        cam = MvCamera()
        dev_list = MV_CC_DEVICE_INFO_LIST()
        # Pick the camera by transport (top = GigE, bottom = USB3), not by list index: the
        # list holds only the cameras that are present, so an index shifts when one is missing.
        ret = MvCamera.MV_CC_EnumDevices(self.dev_type, dev_list)
        if ret != 0 or dev_list.nDeviceNum == 0:
            camera_state[self.cam_key]["online"] = False
            time.sleep(2)
            return

        stDevInfo = cast(dev_list.pDeviceInfo[0], POINTER(MV_CC_DEVICE_INFO)).contents
        # Identity: which physical camera this is. Read from the enumeration record now and
        # published once the camera is open, so a calibration can be checked against it.
        serial = _dev_serial(stDevInfo, self.dev_type)
        ret = cam.MV_CC_CreateHandle(stDevInfo)
        if ret != 0:
            time.sleep(1)
            return

        # Whatever ends the grab - a failed open, the worker stopping, or an exception anywhere
        # in the loop - the camera is released here. Before this, an exception skipped the
        # release: run() reconnected while the device was still opened EXCLUSIVELY by a handle
        # nobody held any more, and an exclusive open of a device already open is refused.
        opened = grabbing = False
        try:
            opened = cam.MV_CC_OpenDevice(MV_ACCESS_Exclusive, 0) == 0
            if opened:
                if self.dev_type == MV_GIGE_DEVICE:
                    self.prepare_gige(cam)
                grabbing = cam.MV_CC_StartGrabbing() == 0
            if grabbing:
                self.grab_frames(cam, serial)
        finally:
            steps = ([cam.MV_CC_StopGrabbing] if grabbing else []) + \
                    ([cam.MV_CC_CloseDevice] if opened else []) + [cam.MV_CC_DestroyHandle]
            for step in steps:
                try:
                    step()
                except Exception:
                    pass
        if not grabbing:
            time.sleep(1)

    def prepare_gige(self, cam):
        """Best-effort GigE stream setup. A too-large packet size is a common reason
        MV_CC_StartGrabbing succeeds but no frame ever arrives (online, fps=0, snapshot 503).
        Failures here are logged and ignored; they must not invent frames."""
        try:
            cam.MV_CC_SetEnumValue("TriggerMode", 0)
        except Exception as e:
            print(f"[TOP CAMERA] TriggerMode off failed: {e}")
        try:
            # Mono8; ignore if the camera rejects it (already Mono, or packed).
            cam.MV_CC_SetEnumValue("PixelFormat", 0x01080001)
        except Exception as e:
            print(f"[TOP CAMERA] PixelFormat Mono8 failed: {e}")
        pkt = 0
        try:
            if hasattr(cam, "MV_CC_GetOptimalPacketSize"):
                pkt = int(cam.MV_CC_GetOptimalPacketSize() or 0)
        except Exception as e:
            print(f"[TOP CAMERA] GetOptimalPacketSize failed: {e}")
            pkt = 0
        if pkt <= 0:
            pkt = 1500
        try:
            rc = cam.MV_CC_SetIntValue("GevSCPSPacketSize", int(pkt))
            print(f"[TOP CAMERA] GevSCPSPacketSize={pkt} rc={rc}")
        except Exception as e:
            print(f"[TOP CAMERA] GevSCPSPacketSize failed: {e}")
        try:
            cam.MV_CC_SetIntValue("GevHeartbeatTimeout", 5000)
        except Exception:
            pass

    def grab_frames(self, cam, serial):
        camera_state[self.cam_key]["serial"] = serial
        camera_state[self.cam_key]["online"] = True
        print(f"[{self.cam_key.upper()} CAMERA] Online & Grabbing frames...")
        cam_settings[self.cam_key]["dirty"] = True   # re-apply after every (re)connect

        data_buf = (c_ubyte * (3072 * 2048 * 2))()
        frame_info = MV_FRAME_OUT_INFO_EX()

        fps_count = 0
        last_time = time.time()
        tip_tick, tip_seen = 0, None
        last_ok = time.time()

        while self.running:
            if cam_settings[self.cam_key]["dirty"]:
                apply_sdk_settings(cam, self.cam_key)
            ret = cam.MV_CC_GetOneFrameTimeout(data_buf, len(data_buf), frame_info, 1000)
            if ret == 0:
                last_ok = time.time()
                w = frame_info.nWidth
                h = frame_info.nHeight
                
                img_data = np.frombuffer(data_buf, dtype=np.uint8, count=w * h)
                img = img_data.reshape((h, w))
                # Measurements take the RAW frame - here, before the contrast and brightness
                # below - and it is copied only while a request is waiting for one. A fault in
                # this hook is recorded, never raised: it must not take the preview down.
                try:
                    frame_slots[self.cam_key].publish(img, _frame_meta(frame_info, w, h, self.cam_key, serial))
                except Exception as e:
                    frame_slots[self.cam_key].fault = f"{type(e).__name__}: {e}"
                stc = cam_settings[self.cam_key]
                if stc["contrast"] != 1.0 or stc["brightness"] != 0:
                    img = cv2.convertScaleAbs(img, alpha=float(stc["contrast"]), beta=float(stc["brightness"]))

                if self.cam_key == "top":
                    preview = cv2.resize(img, (960, 640), interpolation=cv2.INTER_LINEAR)
                    with lock:
                        camera_state["top"]["gray"] = preview
                        camera_state["top"]["full"] = img
                        mk = dict(top_mark)
                    color_img = _render_top_view(preview, 1.0, mk)
                    _, jpeg = cv2.imencode('.jpg', color_img, [int(cv2.IMWRITE_JPEG_QUALITY), 80])
                    with lock:
                        camera_state["top"]["frame"] = jpeg.tobytes()
                        camera_state["top"]["online"] = True
                
                else: # Bottom Fly Camera
                    preview = cv2.resize(img, (640, 512), interpolation=cv2.INTER_LINEAR)
                    with lock:
                        camera_state["bottom"]["gray"] = preview
                    color_img = cv2.cvtColor(preview, cv2.COLOR_GRAY2BGR)
                    ch, cw = color_img.shape[:2]
                    cx, cy = cw // 2, ch // 2

                    # Standard Bottom Crosshair
                    cv2.line(color_img, (cx, 0), (cx, ch), (0, 255, 120), 1)
                    cv2.line(color_img, (0, cy), (cw, cy), (0, 255, 120), 1)
                    cv2.circle(color_img, (cx, cy), 15, (0, 255, 120), 1)
                    cv2.circle(color_img, (cx, cy), 35, (0, 200, 255), 1)

                    _, jpeg_std = cv2.imencode('.jpg', color_img, [int(cv2.IMWRITE_JPEG_QUALITY), 80])

                    # --- SUB-MICRON CALIBRATION ZOOM & CIRCLE DETECTION ---
                    # Crop 400x320 from raw center, shown at 640x512: a 1.6x magnification (640 / 400).
                    raw_cx, raw_cy = w // 2, h // 2
                    crop_w, crop_h = 400, 320
                    x1 = max(0, raw_cx - crop_w // 2)
                    y1 = max(0, raw_cy - crop_h // 2)
                    crop_img = img[y1:y1+crop_h, x1:x1+crop_w]
                    
                    calib_view = cv2.resize(crop_img, (640, 512), interpolation=cv2.INTER_LINEAR)
                    calib_color = cv2.cvtColor(calib_view, cv2.COLOR_GRAY2BGR)
                    cch, ccw = calib_color.shape[:2]
                    ccx, ccy = ccw // 2, cch // 2

                    # Computer Vision: Sub-Pixel Nozzle Tip Centering (Bright Tip Ring + Inner Bore)
                    # Handles both bright metallic tip inside a dark nozzle collar (depth=2)
                    # and isolated bright tip on dark background (depth=0), with dark-tip fallback.
                    blur = cv2.GaussianBlur(calib_view, (5, 5), 1.5)
                    _, thresh_otsu = cv2.threshold(blur, 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)
                    cnts_tree, hier_tree = cv2.findContours(thresh_otsu, cv2.RETR_TREE, cv2.CHAIN_APPROX_SIMPLE)

                    detected = False
                    dx_um, dy_um = 0.0, 0.0
                    r_um = 0.0

                    best_tip = None  # (priority, dist, fx, fy, fradius, hole_info)
                    if cnts_tree and hier_tree is not None:
                        h_arr = hier_tree[0]
                        for idx, c in enumerate(cnts_tree):
                            # depth even = BRIGHT region, depth odd = DARK hole
                            depth = 0
                            par = h_arr[idx][3]
                            while par != -1:
                                depth += 1
                                par = h_arr[par][3]
                            if (depth % 2) != 0:
                                continue
                            area = cv2.contourArea(c)
                            if not (150.0 <= area <= 28000.0):
                                continue
                            bx0, by0, bw0, bh0 = cv2.boundingRect(c)
                            if bx0 <= 2 or by0 <= 2 or (bx0 + bw0) >= (ccw - 2) or (by0 + bh0) >= (cch - 2):
                                continue
                            per = cv2.arcLength(c, True)
                            if per <= 0:
                                continue
                            circ = 4.0 * np.pi * area / (per * per)
                            if circ < 0.65:
                                continue
                            M = cv2.moments(c)
                            if M["m00"] <= 0:
                                continue
                            fx = M["m10"] / M["m00"]
                            fy = M["m01"] / M["m00"]
                            (_, _), fradius = cv2.minEnclosingCircle(c)
                            if fradius > 95.0:
                                continue
                            dist = float(np.hypot(fx - ccx, fy - ccy))
                            if dist >= 200.0:
                                continue

                            # Check if this bright tip contains a centered dark vacuum bore hole
                            hole_info = None
                            child = h_arr[idx][2]
                            while child != -1:
                                hc = cnts_tree[child]
                                ha = cv2.contourArea(hc)
                                hp = cv2.arcLength(hc, True)
                                hcirc = (4.0 * np.pi * ha / (hp * hp)) if hp > 0 else 0.0
                                if ha >= 25.0 and hcirc >= 0.55:
                                    hM = cv2.moments(hc)
                                    if hM["m00"] > 0:
                                        hx = hM["m10"] / hM["m00"]
                                        hy = hM["m01"] / hM["m00"]
                                        if np.hypot(hx - fx, hy - fy) < max(8.0, 0.45 * fradius):
                                            (_, _), hr = cv2.minEnclosingCircle(hc)
                                            hole_info = (hx, hy, hr, hcirc)
                                child = h_arr[child][0]

                            # Priority: 0 = bright tip with dark bore inside dark collar (depth>=2),
                            # 1 = bright tip inside dark collar or bright tip with bore, 2 = isolated bright tip
                            if depth >= 2 and hole_info is not None:
                                prio = 0
                            elif depth >= 2 or hole_info is not None:
                                prio = 1
                            else:
                                prio = 2
                            cand = (prio, dist, fx, fy, float(fradius), hole_info)
                            if best_tip is None or (cand[0], cand[1]) < (best_tip[0], best_tip[1]):
                                best_tip = cand

                    # Fallback: small round dark silhouette tip (only if no bright tip found)
                    if best_tip is None:
                        _, thresh_dark = cv2.threshold(blur, 45, 255, cv2.THRESH_BINARY_INV)
                        dark_cnts, _ = cv2.findContours(thresh_dark, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
                        for c in dark_cnts:
                            area = cv2.contourArea(c)
                            if not (200.0 <= area <= 15000.0):
                                continue
                            bx0, by0, bw0, bh0 = cv2.boundingRect(c)
                            if bx0 <= 2 or by0 <= 2 or (bx0 + bw0) >= (ccw - 2) or (by0 + bh0) >= (cch - 2):
                                continue
                            per = cv2.arcLength(c, True)
                            circ = (4.0 * np.pi * area / (per * per)) if per > 0 else 0.0
                            if circ < 0.72:
                                continue
                            M = cv2.moments(c)
                            if M["m00"] <= 0:
                                continue
                            fx = M["m10"] / M["m00"]
                            fy = M["m01"] / M["m00"]
                            (_, _), fradius = cv2.minEnclosingCircle(c)
                            dist = float(np.hypot(fx - ccx, fy - ccy))
                            if fradius <= 65.0 and dist < 180.0:
                                cand = (3, dist, fx, fy, float(fradius), None)
                                if best_tip is None or cand[1] < best_tip[1]:
                                    best_tip = cand

                    if best_tip is not None:
                        _, _, fx, fy, fradius, hole_info = best_tip
                        # Use the vacuum bore center if a clean round bore was detected inside the tip
                        cx_det, cy_det = (hole_info[0], hole_info[1]) if (hole_info is not None and hole_info[3] >= 0.72) else (fx, fy)
                        detected = True
                        scale_factor = crop_w / ccw
                        dx_px = (cx_det - ccx) * scale_factor
                        dy_px = (cy_det - ccy) * scale_factor
                        dx_um = round(dx_px * MICRONS_PER_PIXEL, 1)
                        dy_um = round(dy_px * MICRONS_PER_PIXEL, 1)
                        r_um = round(fradius * scale_factor * MICRONS_PER_PIXEL, 1)

                        # Draw detected outer tip ring (cyan) and inner bore hole (green)
                        cv2.circle(calib_color, (int(round(fx)), int(round(fy))), int(round(fradius)), (255, 255, 0), 2)
                        if hole_info is not None:
                            cv2.circle(calib_color, (int(round(hole_info[0])), int(round(hole_info[1]))), int(round(hole_info[2])), (0, 255, 0), 1)
                        cv2.circle(calib_color, (int(round(cx_det)), int(round(cy_det))), 3, (0, 255, 255), -1)
                        cv2.line(calib_color, (ccx, ccy), (int(round(cx_det)), int(round(cy_det))), (255, 100, 0), 1)

                    # DISPLAY ONLY (see TIP_SEEN_EVERY): what the core detector sees in this crop.
                    if tip_tick % TIP_SEEN_EVERY == 0:
                        tip_seen = _tip_seen(crop_img)
                    tip_tick += 1

                    # Micron Concentric Rings: 10um, 25um, 50um, 100um, 200um
                    zoom_scale = ccw / crop_w
                    px_per_um = 1.0 / (MICRONS_PER_PIXEL / zoom_scale)
                    
                    for um_val, ring_color in [(10, (0, 255, 100)), (25, (0, 220, 255)), (50, (0, 150, 255)), (100, (150, 100, 255))]:
                        r_px = int(um_val * px_per_um)
                        if r_px > 3:
                            cv2.circle(calib_color, (ccx, ccy), r_px, ring_color, 1)
                            cv2.putText(calib_color, f"{um_val}um", (ccx + r_px + 2, ccy - 2), cv2.FONT_HERSHEY_SIMPLEX, 0.35, ring_color, 1)

                    # Crosshair
                    cv2.line(calib_color, (ccx, 0), (ccx, cch), (0, 255, 0), 1)
                    cv2.line(calib_color, (0, ccy), (ccw, ccy), (0, 255, 0), 1)

                    # Status Box
                    cv2.rectangle(calib_color, (10, 10), (380, 58), (15, 20, 30), -1)
                    cv2.rectangle(calib_color, (10, 10), (380, 58), (50, 70, 100), 1)

                    if detected:
                        is_0201 = abs(dx_um) <= 15.0 and abs(dy_um) <= 15.0
                        stat_color = (0, 255, 0) if is_0201 else (0, 200, 255)
                        msg = "0201 ALIGNED (EXCELLENT)" if is_0201 else "ADJUST JOG TO CENTER"
                        cv2.putText(calib_color, f"DX: {dx_um:+.1f} um | DY: {dy_um:+.1f} um", (20, 32), cv2.FONT_HERSHEY_SIMPLEX, 0.55, stat_color, 2)
                        cv2.putText(calib_color, f"Tip Radius: {r_um:.0f} um | {msg}", (20, 50), cv2.FONT_HERSHEY_SIMPLEX, 0.42, (200, 200, 200), 1)
                    else:
                        cv2.putText(calib_color, "SEARCHING NOZZLE TIP...", (20, 35), cv2.FONT_HERSHEY_SIMPLEX, 0.55, (0, 180, 255), 2)
                        cv2.putText(calib_color, _tip_hint(tip_seen), (20, 50), cv2.FONT_HERSHEY_SIMPLEX, 0.4, (150, 150, 150), 1)

                    _, jpeg_calib = cv2.imencode('.jpg', calib_color, [int(cv2.IMWRITE_JPEG_QUALITY), 85])

                    with lock:
                        camera_state["bottom"]["frame"] = jpeg_std.tobytes()
                        camera_state["bottom"]["calib_frame"] = jpeg_calib.tobytes()
                        camera_state["bottom"]["online"] = True
                        camera_state["bottom"]["offset"] = {
                            "detected": detected,
                            "dx_um": dx_um,
                            "dy_um": dy_um,
                            "radius_um": r_um,
                            "tip_seen": tip_seen      # display only: nothing reads it to move anything
                        }
                        camera_state["bottom"]["offset_t"] = time.monotonic()

                fps_count += 1
                now = time.time()
                if now - last_time >= 1.0:
                    camera_state[self.cam_key]["fps"] = fps_count
                    fps_count = 0
                    last_time = now
            else:
                time.sleep(0.01)
                # A USB3 camera can stall with the handle still open: every grab then times out and
                # the preview freezes on the last image forever (machine PC, 2026-10-23, twice in
                # minutes). No frame for 3 s -> leave, so capture_loop's finally releases the device
                # and the next pass opens it again.
                if time.time() - last_ok > 3.0:
                    print(f"[{self.cam_key.upper()} CAMERA] no frame for 3 s (SDK code {ret:#x}) - reconnecting")
                    camera_state[self.cam_key]["online"] = False
                    return
        # The camera is stopped, closed and released by capture_loop's finally.


# =======================================================================================
# /api/v2 - measurements on fresh raw frames (plan0201 section 5.1)
# =======================================================================================
# GET, read-only, no state change:
#   /api/v2/health?cam=bottom                 can this camera be measured on, and if not, why
#   /api/v2/dots?cam=top&pitch_mm=1.0         one plate image: the fit_plate summary
#   /api/v2/tip?cam=bottom&near=u,v           the nozzle tip, sub-pixel
# optional on dots and tip: frames=N, how many fresh frames must agree - 2..5 top, 3..5 bottom,
# default the minimum (fewer could not fail the settle check); on tip: search_px.
#   /api/v2/cal/active                        the active record of each kind, and the bridges
#                                             (from records that still hash to their ids only)
#   /api/v2/cal/history?kind=&limit=          every stored record, newest first
#   /api/v2/cal/record/<id>                   one record, and whether it still hashes to its id
#   /api/v2/session/<id>                      is this session still the live one: the page asks
#                                             before every motion op of its plan (404 not_found,
#                                             abort true, once it was cancelled or ended)
#
# POST, Origin-checked, JSON body (the calibration sessions - vision_session.py):
#   /api/v2/session/begin         {kind, params, status, calib} -> {ok, session_id, steps, stage,
#                                 envelope}; kind plate (B1), tipgrid (B2), axes (B3), or the part
#                                 kinds (C7): part (a part on the nozzle, executor page or server:
#                                 disposition evidence), part_turns (the R scale: disposition record,
#                                 r_cal) and part_verify (the residuals: disposition report)
#   /api/v2/session/<id>/sample   {i, status} -> the settled fresh frames of step i measured:
#                                 {ok, live, replace_remaining?, insert?} or {ok false, reason,
#                                 detail, abort}
#   /api/v2/session/<id>/finish   fit, verdict, store -> {ok, record_id, result, verdict,
#                                 activated, images}; an ok verdict is activated at once. A part
#                                 (disposition evidence) answers {ok, verdict, reason, detail, r_steps,
#                                 gantry_add_mm, rotate_deg_actual, sigma_um, evidence_ids, result}:
#                                 its verdict is stored as evidence (pick_verify or pick_reject), nothing
#                                 is activated, and a reject carries no correction numbers. part_verify
#                                 (disposition report) stores nothing.
#   /api/v2/session/<id>/cancel   ends the session (and stops nothing that is moving)
#   /api/v2/cal/activate?id=      makes a warn-level record active; a fail-level one is refused
#   /api/v2/aoi/capture           {job, role ref|post, part, cam} -> a settled picture of one site, stored lossless
#   /api/v2/aoi/inspect           {job, part, tol, neighbours, cam_offset_mm} -> is the part there, where, turned how
#   /api/v2/aoi/board             {job, expected} -> accept / reject / review of the board (GET /api/v2/aoi/job and
#                                 /api/v2/aoi/jobs read what is kept). See the AOI section below and docs/AOI.md.
# A session PLANS motion and never sends any: the page executes the plan through the PS server
# (:8080) and asks for a sample at each measure op. One session at a time: a begin while one
# exists is session_busy, however long it has been idle - its page may be at an ask step or in
# its confirm dialog. Taking over is the operator's decision: the page cancels that session by
# the id session_busy names, then begins.
#
# Every answer is a JSON object with "ok"; a refusal carries "reason" (an id the page
# translates - plan0201 section 7) and "detail". The HTTP status only sorts them:
#   200  the measurement ran: ok true, or ok false with tip_not_found / too_few_dots /
#        no_lattice / not_settled; a session sample or finish that ended the run (abort true)
#   400  bad_request / bad_json, 403 origin_refused, 404 not_found, 405 method_not_allowed
#   409  the frames cannot be used: pixel_format / image_size_changed / camera_changed /
#        camera_reconnected; session_busy; a plan or a record the session refuses
#   500  internal_error, which includes a calibration store that exists and cannot be read
#   501  not_available (no session kind is pending: LATER_KINDS is empty since C7)
#   503  camera_stale (no fresh frame), vision_unavailable
# Every v2 answer carries Cache-Control: no-store - a measurement is about now.
#
# Every refusal of a session sample or finish carries "abort": true when the session is over
# (the page stops the run there: not_found for one that was cancelled, ended or never existed),
# false when the same step may be asked for again (camera_stale, not_settled, pixel_format and
# the other frame problems; session_busy while another request on it runs). Neither moves
# anything back. The page stops on ANY ok false all the same - abort says only whether the
# session can still be continued after the cause is fixed.
#
# V2_REASONS lists every reason id answered here. Eight of them are NOT in plan0201 section 7,
# so the page's VISION_FA (commit C5) must add Persian text for them; the first four can reach
# the operator in normal use:
#   vision_unavailable   vision_core.py did not import on this PC (detail.error says why); the
#                        streams work, nothing can be measured
#   internal_error       an unexpected error, or vision-cal/active.json or a record it points to
#                        that cannot be read (detail.error names the file): every measurement on
#                        that camera refuses until the file is fixed
#   no_lattice           dots were found but they do not lie on a grid - no plate in view (sensor
#                        noise, a textured surface, scattered dust), or one too dirty to index
#   camera_reconnected   the camera was reconnected during the request and the frames come from
#                        two cameras; nothing was measured, asking again measures on the new one
#   bad_request, bad_json, not_found, method_not_allowed: requests the page never makes
# The session endpoints also pass on vision_session's own refusals (plan_outside_limits,
# index_ambiguous, nozzle_unhomed, not_available, pose_mismatch, ...): every one of those, and
# every id here, is in vision_session.REASONS - the one list VISION_FA is checked against.
# Detail values that section 7's templates interpolate can be null, and the page must print
# them as "unknown": camera_stale "age" when no frame has arrived since the service started,
# not_settled "spread" when the frames could not be matched to each other (the plate moved by
# more than 0.3 pitch between them).
#
# POSTs write state (the calibration sessions), so each one is Origin-checked before anything
# else. This service answers everything with Access-Control-Allow-Origin: *, so without the
# check any web page open in the same browser could write a calibration. Allowed: the console
# pages (localhost / 127.0.0.1, ports 8080 and 8085), and no Origin at all (a local script).
#
# Pixels are vision_core's: (u, v) = (column, row) of the FULL-RESOLUTION raw frame, with the
# image centre at ((w-1)/2, (h-1)/2) - not the preview's pixels the older endpoints use.

V2_ALLOWED_ORIGINS = ("http://localhost:8080", "http://localhost:8085",
                      "http://127.0.0.1:8080", "http://127.0.0.1:8085")
V2_MAX_BODY = 1 << 20

# plan0201 section 3, "Settle and freshness".
FRESH_TIMEOUT_S = 1.5       # no new frame for this long -> camera_stale
SETTLE_TIMEOUT_S = 2.5      # still moving after this long -> not_settled
SETTLE_FRAMES = {"top": 2, "bottom": 3}
TIP_SETTLE_PX = 0.15        # peak-to-peak spread of the tip centre over the frames
DOTS_SETTLE_PX = 0.05       # median dot shift between the frames
# A focus sweep's sharpness (B3, commit C6): peak-to-peak over the frames, as a fraction of their
# mean - a nozzle still swinging after its Z move blurs some frames. A tip's sharpness in its
# window varies about 0.4 % from frame to frame with 2 DN of noise (simulated), so 3 % is a
# still nozzle with room to spare; the figure is a decision, not a measurement of this machine.
SHARP_SETTLE_REL = 0.03
DOTS_MIN = 9                # index_lattice's own floor: fewer dots are no lattice
# A plate image fits its lattice to a tiny fraction of the pitch; anything else does not.
# index_lattice accepts a dot whose fractional index error is under 0.3, so about a third of
# RANDOM blobs index onto some lattice, and a fit through them has an rms near 0.2 pitch
# (measured: uniform sensor noise 0.236-0.243 pitch, 300 and 1500 scattered dots 0.21 and
# 0.23). Synthetic plates fit to 0.0002-0.003 pitch, and a grid with 1 px of centroid jitter
# at 16.7 um/px to 0.024. Above this fraction the answer is no_lattice, never ok.
DOTS_MAX_RMS_PITCH = 0.1

V2_REASONS = (
    # plan0201 section 7
    "camera_stale", "not_settled", "pixel_format", "image_size_changed", "camera_changed",
    "too_few_dots", "tip_not_found", "origin_refused", "session_busy", "fit_residual",
    # not in section 7 (see above)
    "no_lattice", "camera_reconnected", "vision_unavailable", "internal_error",
    "bad_request", "bad_json", "not_found", "method_not_allowed",
)

# The calibration store: vision_session.Store(VCAL_ROOT) - records/<id>.json, never
# overwritten; records/<id>.samples.json, the measurements a record was fitted from; active.json,
# {kind: record id}. Written by the session endpoints below, and read before every measurement
# to check that the frames come from the camera, and at the size, the active calibration was
# made with.
VCAL_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "vision-cal")
CAL_KINDS = ("top_plate", "bottom_map", "nozzle_axes", "r_cal")
_RECORD_ID = re.compile(r"^[a-z0-9_]+-[0-9a-f]{16}\Z")     # \Z: "$" would pass a trailing "\n"


class _V2Refusal(Exception):
    """An answer with ok false. Raised anywhere below a route; v2_dispatch returns it."""

    def __init__(self, status, reason, **detail):
        super().__init__(reason)
        self.status = status
        self.body = {"ok": False, "reason": reason, "detail": detail}


def _active_calibration():
    """{kind: record} for the records vision-cal/active.json points to ({kind: record id}).

    No store, no active.json, or a kind without a record: nothing is active for it. A pointer
    or a record that exists and cannot be read RAISES - a calibration that cannot be read must
    not pass for one that is not there."""
    path = os.path.join(VCAL_ROOT, "active.json")
    if not os.path.exists(path):
        return {}
    with open(path, encoding="utf-8") as f:
        active = json.load(f)
    if not isinstance(active, dict):
        raise ValueError("vision-cal/active.json is not a JSON object")
    out = {}
    for kind in CAL_KINDS:
        rid = active.get(kind)
        if rid is None:
            continue
        if not isinstance(rid, str) or not _RECORD_ID.match(rid):
            raise ValueError(f"vision-cal/active.json: {kind} is not a record id")
        with open(os.path.join(VCAL_ROOT, "records", rid + ".json"), encoding="utf-8") as f:
            rec = json.load(f)
        if not isinstance(rec, dict):
            raise ValueError(f"vision-cal/records/{rid}.json is not a JSON object")
        out[kind] = dict(rec, id=rid)
    return out


def _identity_problem(cam, w, h, serial):
    """May frames of `cam`, w x h, from the camera with `serial`, be measured against its active
    calibration? Returns (problem, info): problem is None or (reason, detail).

    A record names its camera in record["camera"] = {"cam": "top"|"bottom", "serial": ...} and
    its frame in record["image"] = {"w", "h"} (plan0201 section 2: every pixel quantity carries
    its image size). A record naming another camera, or none, is not checked here. A record
    made while the serial could not be read can be held to its image size only, and info says
    so (serial_checked false) rather than implying more. A record of this camera WITHOUT an
    image size is malformed, not a size change: it RAISES, naming itself, like any record that
    cannot be read (500 internal_error) - the size is always known when a record is made."""
    checked, serial_checked = [], True
    for _kind, rec in sorted(_active_calibration().items()):
        camrec = rec.get("camera") or {}
        if not isinstance(camrec, dict):
            raise ValueError(f"vision-cal/records/{rec['id']}.json: 'camera' is not an object")
        if camrec.get("cam") != cam:
            continue
        img = rec.get("image")
        cw, ch = (img.get("w"), img.get("h")) if isinstance(img, dict) else (None, None)
        if not all(isinstance(x, int) and not isinstance(x, bool) and x > 0 for x in (cw, ch)):
            raise ValueError(f"vision-cal/records/{rec['id']}.json names camera {cam} but no image size")
        checked.append(rec["id"])
        cal_serial = camrec.get("serial")
        if cal_serial is None:
            serial_checked = False
        elif cal_serial != serial:
            return ("camera_changed", {"cam": cam, "serial": serial, "cal_serial": cal_serial,
                                       "record": rec["id"]}), None
        if (cw, ch) != (w, h):
            return ("image_size_changed", {"cam": cam, "w": w, "h": h, "cw": cw, "ch": ch,
                                           "record": rec["id"]}), None
    return None, {"records": checked, "serial_checked": serial_checked if checked else None}


def _q(qs, name, default=None):
    v = qs.get(name)
    return v[0] if v else default


def _q_cam(qs, default):
    cam = _q(qs, "cam", default)
    if cam not in frame_slots:
        raise _V2Refusal(400, "bad_request", param="cam", value=cam)
    return cam


def _q_float(qs, name, lo, hi):
    raw = _q(qs, name)
    if raw is None:
        return None
    try:
        v = float(raw)
    except ValueError:
        v = float("nan")
    if not (math.isfinite(v) and lo <= v <= hi):
        raise _V2Refusal(400, "bad_request", param=name, value=raw)
    return v


def _q_frames(qs, cam):
    """frames=: how many fresh frames must agree. Never fewer than the plan's settle count for
    the camera (SETTLE_FRAMES): one frame has no spread, so frames=1 would answer ok with
    spread 0 for a tip still swinging - the not_settled check switched off with no sign of it."""
    raw = _q(qs, "frames")
    lo = SETTLE_FRAMES[cam]
    if raw is None:
        return lo
    try:
        n = int(raw)
    except ValueError:
        n = 0
    if not lo <= n <= 5:
        raise _V2Refusal(400, "bad_request", param="frames", value=raw)
    return n


def _header(headers, name):
    """A request header, case-insensitively, from the handler's message or a plain dict."""
    if headers is None:
        return None
    v = headers.get(name)
    if v is None and isinstance(headers, dict):
        for k, val in headers.items():
            if str(k).lower() == name.lower():
                return val
    return v


def _origin_refusal(headers):
    """(403, body) for a POST from a page that is not this console's, else None."""
    origin = _header(headers, "Origin")
    if origin is not None and origin not in V2_ALLOWED_ORIGINS:
        return 403, {"ok": False, "reason": "origin_refused", "detail": {"origin": origin}}
    return None


def _age_ms(t):
    return None if t is None else round((time.monotonic() - t) * 1000.0, 1)


def _fmt_name(meta):
    pt = meta.get("pixel_type")
    if pt is not None:
        return "Mono8" if pt == PIXEL_MONO8 else "0x%08X" % (pt & 0xFFFFFFFF)
    if meta.get("frame_len") is not None:
        return "Mono8" if meta.get("mono8") else "%s bytes for %sx%s" % (meta["frame_len"], meta.get("w"), meta.get("h"))
    return "unknown"


def _fresh_frames(cam, n, check_identity=True):
    """n frames of `cam` handed over after this call (FrameSlot.fresh), each one checked: Mono8,
    one size, one camera, and - unless check_identity is False (a run that re-calibrates this
    camera) - the camera and size the active calibration was made with. Raises _V2Refusal
    otherwise."""
    slot = frame_slots[cam]
    got = slot.fresh(n, skip=1, timeout=FRESH_TIMEOUT_S)
    if got is None:
        _seq, t_last, _meta = slot.snapshot()
        age = None if t_last is None else round(time.monotonic() - t_last, 1)
        raise _V2Refusal(503, "camera_stale", cam=cam, age=age)
    w, h = got[0][2].get("w"), got[0][2].get("h")
    serial = got[0][2].get("serial")
    for _seq, img, meta in got:
        if meta.get("mono8") is not True:
            raise _V2Refusal(409, "pixel_format", cam=cam, fmt=_fmt_name(meta))
        if (meta.get("w"), meta.get("h")) != (w, h) or img.shape != (h, w):
            raise _V2Refusal(409, "image_size_changed", cam=cam, w=meta.get("w"), h=meta.get("h"),
                             cw=w, ch=h)
        if meta.get("serial") != serial:
            # The camera was reconnected in the middle of the request, and another one answered.
            # Not camera_changed: that names a calibration, and there may be none. Asking again
            # measures on frames all from the camera now open, and the identity check below
            # then holds THAT camera to the calibration.
            raise _V2Refusal(409, "camera_reconnected", cam=cam, serial=meta.get("serial"),
                             earlier_serial=serial)
    if check_identity:
        # The serial the FRAMES carry (read when their camera was opened), not whatever the
        # worker holds now: the check is about the images being measured.
        problem, _info = _identity_problem(cam, w, h, serial)
        if problem:
            raise _V2Refusal(409, problem[0], **problem[1])
    return got


def _settled(cam, n, measure, spread_of, tol, check_identity=True, what=None):
    """Measure n fresh frames until the results agree to `tol` (spread_of -> peak-to-peak), on
    new frames each time, for at most SETTLE_TIMEOUT_S - then not_settled: a gantry still
    ringing or a part still swinging biases a measurement, and averaging does not remove it.
    what: the session measurement's kind, given back in not_settled's detail when set (a
    sharpness spread is a fraction of the mean, not pixels).
    A frame the measurement fails on ends the call with that failure (ok false, status 200).
    Returns (frames, results, spread, seconds)."""
    t0 = time.monotonic()
    while True:
        got = _fresh_frames(cam, n, check_identity)
        res = []
        for seq, img, _meta in got:
            r = measure(img)
            if not r.get("ok"):
                refusal = _V2Refusal(200, r["reason"])
                refusal.body["detail"] = dict(r.get("detail") or {}, cam=cam, seq=seq)
                raise refusal
            res.append(r)
        spread = spread_of(res)
        elapsed = time.monotonic() - t0
        if spread <= tol:       # a NaN spread is never settled
            return got, res, float(spread), elapsed
        if elapsed >= SETTLE_TIMEOUT_S:
            extra = {"what": what} if what else {}
            if what != "sharpness":
                # What the last attempt's frames were, so a reader can tell a tip that moved from a detector that
                # changed its mind (cause: candidate | soft_edge | moving; frames: u, v, r_px, ... of each).
                extra.update(vcore.settle_cause(res) or {})
            raise _V2Refusal(200, "not_settled", cam=cam, t=round(elapsed, 2),
                             spread=round(spread, 3) if math.isfinite(spread) else None, tol=tol, **extra)


def _frames_block(got, spread, elapsed):
    """Which frames a result came from, and how old the newest one is now. frame_ts gives each
    frame its own stamps: seq, the camera's frame number, the host time the SDK gave it
    (nHostTimeStamp, ms) and how old it was when this answer was made (age_ms, from the moment the
    grab loop published it)."""
    last = got[-1][2]
    return {"frames": len(got), "seq": got[-1][0], "seqs": [g[0] for g in got],
            "frame_num": last.get("frame_num"), "age_ms": _age_ms(last.get("t")),
            "serial": last.get("serial"), "image": {"w": last.get("w"), "h": last.get("h")},
            "spread_px": round(spread, 4), "elapsed_ms": round(elapsed * 1000.0, 1),
            "frame_ts": [{"seq": g[0], "frame_num": (g[2] or {}).get("frame_num"),
                          "host_ts": (g[2] or {}).get("host_ts"), "age_ms": _age_ms((g[2] or {}).get("t"))}
                         for g in got]}


def _tip_one(img, near, search_px):
    t, why = vcore.detect_tip_why(img, near, search_px)
    if t is None:
        # why: the code detect_tip_why gives (saturated, flat, touches_edge, no_circle, no_edge, not_round,
        # contrast, ambiguous) and the numbers that code carries, among them cands: what the detector saw.
        detail = {"why": why["code"]}
        detail.update((k, v) for k, v in why.items() if k != "code")
        return {"ok": False, "reason": "tip_not_found", "detail": detail}
    return dict(t, ok=True)


def _dots_one(img, pitch_mm):
    """detect_blobs -> index_lattice -> fit_plate on one frame, or ok false: too_few_dots, or
    no_lattice when the dots that indexed do not fit a grid (DOTS_MAX_RMS_PITCH) - ok means a
    plate is in view, not merely that a fit ran."""
    H, W = img.shape
    det = vcore.detect_blobs(img)
    n_found = 0 if det is None else len(det["points"])
    lat = vcore.index_lattice(det["points"], W, H) if n_found >= DOTS_MIN else None
    if lat is None:
        return {"ok": False, "reason": "too_few_dots", "detail": {"n": n_found, "min": DOTS_MIN}}
    ij, mask = lat
    P, IJ = det["points"][mask], ij[mask]
    fit = vcore.fit_plate(P, IJ, pitch_mm, W, H) if len(P) >= DOTS_MIN else None
    dec = vcore.decompose_2x2(fit["J_mm_per_px"]) if fit is not None else None
    um = 1000.0 * math.sqrt(abs(dec["det"])) if dec is not None else 0.0
    if not (um > 0.0 and math.isfinite(um)):
        return {"ok": False, "reason": "too_few_dots", "detail": {"n": int(len(P)), "min": DOTS_MIN}}
    lim_um = DOTS_MAX_RMS_PITCH * pitch_mm * 1000.0
    if not fit["rms_um"] <= lim_um:      # NaN refuses too
        return {"ok": False, "reason": "no_lattice",
                "detail": {"n": int(fit["n"]), "rms_um": round(float(fit["rms_um"]), 1),
                           "lim_um": round(lim_um, 1), "pitch_mm": pitch_mm}}
    c = np.array([(W - 1) / 2.0, (H - 1) / 2.0])
    k = int(np.argmin(((P - c) ** 2).sum(axis=1)))
    return {"ok": True, "points": P, "centre": P[k], "pitch_px": pitch_mm * 1000.0 / um,
            "n": fit["n"], "rejected": fit["rejected"], "deg": fit["deg"], "um_per_px": um,
            "rot_deg": dec["rot_deg"], "mirrored": dec["mirrored"], "rms_um": fit["rms_um"],
            "max_um": fit["max_um"], "hull_frac": fit["hull_frac"],
            "distortion_max_um": fit["distortion_max_um"], "polarity": det["polarity"],
            "n_outliers": det["n_outliers"]}


def _dot_shift(P0, P1, pitch_px):
    """Median (du, dv) of frame 1's dots against frame 0's, each matched to the nearest frame-0
    dot within 0.3 pitch; None when fewer than half of them match (the plate moved by a large
    part of a pitch, or a different plate)."""
    grid = {}
    for k, (u, v) in enumerate(P0):
        grid.setdefault((int(u // pitch_px), int(v // pitch_px)), []).append(k)
    lim2 = (0.3 * pitch_px) ** 2
    du, dv = [], []
    for u, v in P1:
        cu, cv = int(u // pitch_px), int(v // pitch_px)
        best = None
        for gu in (cu - 1, cu, cu + 1):
            for gv in (cv - 1, cv, cv + 1):
                for k in grid.get((gu, gv), ()):
                    d2 = (P0[k, 0] - u) ** 2 + (P0[k, 1] - v) ** 2
                    if d2 <= lim2 and (best is None or d2 < best[0]):
                        best = (d2, k)
        if best is not None:
            du.append(u - P0[best[1], 0])
            dv.append(v - P0[best[1], 1])
    if len(du) < max(3, 0.5 * min(len(P0), len(P1))):
        return None
    return float(np.median(du)), float(np.median(dv))


def _dots_spread(res):
    """The plate's movement between the frames: each frame's median dot shift against the
    first, peak to peak. Stores each frame's shift in its result."""
    res[0]["shift"] = (0.0, 0.0)
    for r in res[1:]:
        s = _dot_shift(res[0]["points"], r["points"], res[0]["pitch_px"])
        if s is None:
            return float("inf")
        r["shift"] = s
    return vcore.settle([r["shift"] for r in res], DOTS_SETTLE_PX)[1]


def _v2_health(qs):
    cam = _q_cam(qs, "bottom")
    slot = frame_slots[cam]
    seq, t_last, meta = slot.snapshot()
    with lock:
        st = camera_state[cam]
        online, fps, model, serial = bool(st["online"]), st["fps"], st["model"], st.get("serial")
    age_ms = _age_ms(t_last)
    stale = age_ms is None or age_ms > FRESH_TIMEOUT_S * 1000.0
    w, h, mono8 = meta.get("w"), meta.get("h"), meta.get("mono8")
    problem, ident = (None, None) if not (w and h) else _identity_problem(cam, w, h, serial)
    expected = vcore.EXPECTED_SERIALS.get(cam)
    if not online or stale:
        reason, detail = "camera_stale", {"cam": cam, "age": None if age_ms is None else round(age_ms / 1000.0, 1)}
    elif mono8 is not True:
        reason, detail = "pixel_format", {"cam": cam, "fmt": _fmt_name(meta)}
    elif problem:
        reason, detail = problem
    else:
        reason, detail = None, {}
    return 200, {
        "ok": reason is None, "reason": reason, "detail": detail, "cam": cam,
        "online": online, "stale": stale, "age_ms": age_ms, "fps": fps, "seq": seq,
        "frame_num": meta.get("frame_num"),
        # Identity: the serial read from the device at open (None = could not be read), and
        # the one docs/camera-integration.md records. A mismatch with the document is REPORTED,
        # not refused; a mismatch with the active calibration is refused (camera_changed).
        "serial": serial, "expected_serial": expected,
        "serial_matches_doc": None if serial is None else serial == expected,
        "model": model, "w": w, "h": h, "pixel_type": meta.get("pixel_type"),
        "pixel_format": _fmt_name(meta) if meta else None, "mono8": mono8,
        "calibration": ident, "hook_fault": slot.fault,
    }


def _v2_dots(qs):
    cam = _q_cam(qs, "top")
    pitch = _q_float(qs, "pitch_mm", 0.01, 50.0)
    if pitch is None:
        raise _V2Refusal(400, "bad_request", param="pitch_mm", value=None)
    n = _q_frames(qs, cam)
    got, res, spread, elapsed = _settled(cam, n, lambda img: _dots_one(img, pitch), _dots_spread,
                                         DOTS_SETTLE_PX)
    r0 = res[0]
    centre = np.asarray(r0["centre"]) + np.mean([r["shift"] for r in res], axis=0)
    out = {"ok": True, "cam": cam, "pitch_mm": pitch,
           "centre_dot": {"u": float(centre[0]), "v": float(centre[1])}}
    for key in ("n", "rejected", "deg", "um_per_px", "rot_deg", "mirrored", "rms_um", "max_um",
                "hull_frac", "distortion_max_um", "polarity", "n_outliers"):
        out[key] = r0[key]
    out.update(_frames_block(got, spread, elapsed))
    return 200, out


def _v2_tip(qs):
    cam = _q_cam(qs, "bottom")
    near = None
    raw = _q(qs, "near")
    if raw is not None:
        try:
            near = [float(t) for t in raw.split(",")]
        except ValueError:
            near = []
        if len(near) != 2 or not all(math.isfinite(t) for t in near):
            raise _V2Refusal(400, "bad_request", param="near", value=raw)
    search = _q_float(qs, "search_px", 8.0, 4096.0)
    n = _q_frames(qs, cam)

    def spread_of(res):
        return vcore.settle([(r["u"], r["v"]) for r in res], TIP_SETTLE_PX)[1]

    got, res, spread, elapsed = _settled(cam, n, lambda img: _tip_one(img, near, search), spread_of,
                                         TIP_SETTLE_PX)
    out = {"ok": True, "cam": cam, "near": near, "search_px": search,
           "u": float(np.mean([r["u"] for r in res])), "v": float(np.mean([r["v"] for r in res])),
           "r_px": float(np.mean([r["r_px"] for r in res])),
           "edge_rms_px": float(max(r["edge_rms_px"] for r in res)),
           "sharpness": float(np.mean([r["sharpness"] for r in res])),
           "polarity": res[-1]["polarity"]}
    out.update(_frames_block(got, spread, elapsed))
    return 200, out


# ---------------------------------------------------------------------------------------
# Calibration sessions and the record store (plan0201 commit C4)
# ---------------------------------------------------------------------------------------
# vision_session plans and grades; this service measures and stores. The session holds the
# plan, the measurements and the fit; the page executes the plan's ops through the PS server
# and calls sample at each measure op. Records are immutable (vision_session.Store); the first
# and last full-resolution frames of each run go to the evidence archive as kind and outcome
# "calibration", which _prune_images never evicts.
#
# WARNING What is NOT claimed here - the residuals every session plan runs under:
#   * This service sends no motion and stops none: the page moves the machine, and the E-stop -
#     single-channel, and it needs a person - is the only stop. There is no external device
#     monitoring and no guard interlock. cancel ends the session here; it stops nothing that is
#     already moving.
#   * Nothing detects Y1/Y2 racking; the plate session's yaw figure is a one-off indicator.
#   * The soft limits a plan is checked against exist only in host software, relative to the
#     datum of the session; no controller or drive enforces any travel limit on this machine.
#   * The head and gantry boards acknowledge nothing: a Z height or an R angle in a status is
#     what was sent, not where the nozzle is.
#   * A verdict grades a fit. An ok calibration is not a safety function and makes no motion safe.

CAL_JPEG_QUALITY = 95       # the calibration evidence frames: full resolution, JPEG q95


def _software_block():
    """The software a record is made with: the sha256 of the three source files and the python /
    OpenCV / numpy versions. Read once, at import - the code that is running, not whatever is on
    disk by the time a session finishes."""
    if vsess is None:
        return None
    return vsess.software_block({"vision_core.py": vcore.__file__, "vision_session.py": vsess.__file__,
                                 "camera_service.py": os.path.abspath(__file__)})


SOFTWARE = _software_block()


class _LiveSession:
    """The one session this service holds: vision_session's state machine, the lock a sample or
    finish holds while it runs, and when it was last used (reported as idle_s; a session is
    never replaced for being idle - its page may be waiting on the operator)."""

    def __init__(self, sid, core):
        self.id = sid
        self.core = core
        self.busy = threading.Lock()
        self.t_active = time.monotonic()
        self.fin = None         # finish()'s result, kept until it is stored


_session_lock = threading.Lock()    # guards _session
_session = None                     # the live session, or None
_store_lock = threading.Lock()      # serialises writes to the record store, active.json, and the evidence images
                                    # written before their rows; prune takes it too (C7 review). Not reentrant.


def _cal_store():
    return vsess.Store(VCAL_ROOT)


def _session_take(sid):
    """The live session `sid`, with its busy lock now held by the caller. Refused: not_found when
    there is no such session (finished, aborted or cancelled - the run is over: abort true),
    session_busy while another request on it runs (the same step may be asked again: abort
    false)."""
    with _session_lock:
        live = _session
        if live is None or live.id != sid:
            r = _V2Refusal(404, "not_found", session_id=sid, why="no_such_session")
            r.body["abort"] = True
            raise r
        if not live.busy.acquire(blocking=False):
            r = _V2Refusal(409, "session_busy", session_id=sid, kind=live.core.kind, why="request_in_progress")
            r.body["abort"] = False
            raise r
        return live


def _session_drop(live):
    global _session
    with _session_lock:
        if _session is live:
            _session = None


def _session_call(sid, work):
    """Run work(live) on session `sid` with its busy lock held. Every refusal says whether the
    run is over (abort). An unexpected error ends the session: its state cannot be trusted any
    more, and a calibration must not continue from it."""
    live = _session_take(sid)
    try:
        return work(live)
    except _V2Refusal as r:
        r.body.setdefault("abort", False)
        live.t_active = time.monotonic()
        raise
    except Exception as e:
        if vsess is not None and isinstance(e, vsess.Refusal):
            if e.abort:
                _session_drop(live)
            else:
                live.t_active = time.monotonic()
            raise
        _session_drop(live)
        live.core.ended = live.core.ended or "internal_error"
        return 500, {"ok": False, "reason": "internal_error", "abort": True,
                     "detail": {"error": f"{type(e).__name__}: {e}", "session_id": sid}}
    finally:
        live.busy.release()


def _tip_spread(res):
    return vcore.settle([(r["u"], r["v"]) for r in res], TIP_SETTLE_PX)[1]


def _sharp_spread(res):
    """Peak-to-peak of the frames' sharpness over their mean (SHARP_SETTLE_REL); inf for a mean
    that is not positive - a window with nothing in it is never settled."""
    vals = [float(r["sharpness"]) for r in res]
    m = sum(vals) / len(vals) if vals else 0.0
    if not (m > 0.0 and math.isfinite(m)):
        return float("inf")
    return (max(vals) - min(vals)) / m


def _verified_active():
    """The active records as a session may use them: {kind: record} for each that still hashes
    to its id and whose samples match (Store.verify), and {kind: {id, verified: False, why}} -
    no result to take anything from - for each that does not. A record edited by hand must not
    feed a bridge, a centring move or another record's scale."""
    store = _cal_store()
    out = {}
    for kind, rec in _active_calibration().items():
        ok, why = store.verify(rec["id"])
        out[kind] = rec if ok else {"id": rec["id"], "kind": kind, "verified": False, "why": why}
    return out


def _v2_session_begin(qs, data):
    """A new session and its plan. One at a time: a begin while a session exists is
    session_busy, naming it, however long it has been idle - its page may be at an ask step
    with the operator jogging, or in its confirm dialog, and taking it over silently would put
    two pages' plans on the machine at once. Replacing it is the operator's decision: the page
    cancels it by that id (session/<id>/cancel), then begins.
    WARNING session_busy keeps this service's sessions apart; it does not stop a page from
    sending motion through the PS server, and a cancelled session's page keeps running its
    plan until it next asks GET session/<id> (before every motion op) or for a sample. The
    E-stop - single-channel, and it needs a person - is the only stop; no EDM, no guard
    interlock."""
    global _session
    params = data.get("params")
    if params is None:
        params = {}
    if not isinstance(params, dict):
        raise _V2Refusal(400, "bad_request", param="params")
    with _session_lock:
        cur = _session
        if cur is not None:
            raise _V2Refusal(409, "session_busy", session_id=cur.id, kind=cur.core.kind,
                             idle_s=round(time.monotonic() - cur.t_active, 1), busy=cur.busy.locked(),
                             why="another_session")
        # Plans, and refuses a plan that would leave the soft limits, before any step runs.
        core = vsess.open_session(data.get("kind"), params, data.get("status"), data.get("calib"),
                                  _verified_active())
        sid = os.urandom(8).hex()
        core.session_id = sid
        _session = _LiveSession(sid, core)
    return 200, {"ok": True, "session_id": sid, "kind": core.kind, "record_kind": core.record_kind,
                 "disposition": core.disposition, "executor": (core.params or {}).get("executor"),
                 "cam": core.cam, "stage": "bootstrap", "steps": core.steps, "next_i": core.next_i,
                 "envelope": core.envelope()}


def _v2_session_get(sid, qs):
    """Is session `sid` still the live one? The page asks before every motion op of its plan, so
    a run whose session was cancelled from another window stops before its next move instead of
    at its next measurement. 404 not_found (abort true) once it is gone."""
    with _session_lock:
        live = _session
        if live is None or live.id != sid:
            return 404, {"ok": False, "reason": "not_found", "abort": True,
                         "detail": {"session_id": sid, "why": "no_such_session"}}
        return 200, {"ok": True, "session_id": sid, "kind": live.core.kind, "next_i": live.core.next_i,
                     "busy": live.busy.locked(), "idle_s": round(time.monotonic() - live.t_active, 1)}


def _v2_session_sample(sid, qs, data):
    """Step i of the plan: the pose is checked against the status the page read right before
    the call, then settled fresh frames of the step's camera are measured and handed to the
    session. A frame the measurement fails on (too_few_dots, no_lattice, tip_not_found) ends the
    run - except a tip missing at the tip grid's first stop, or where B3 looks for a nozzle's tip,
    which the session answers with an ask step (ok, and an ask op in replace_remaining); a camera
    problem (camera_stale, not_settled, pixel_format...) does not end it. Each measurement settles
    by its own rule: dots DOTS_SETTLE_PX, a tip TIP_SETTLE_PX, a focus sweep's sharpness
    SHARP_SETTLE_REL."""
    def work(live):
        core = live.core
        i = data.get("i")
        spec = core.measure_spec(i)
        status = data.get("status")
        if not isinstance(status, dict):
            raise _V2Refusal(400, "bad_request", param="status")
        bad = core.check_pose(i, status)
        if bad:
            _session_drop(live)
            return 200, bad
        failed = []

        def measure(img):
            r = core.measure_one(i, img)
            if not r.get("ok"):
                failed.append(r)
            return r

        if spec["what"] == "dots":
            spread_of, tol = _dots_spread, DOTS_SETTLE_PX
        elif spec["what"] == "sharpness":
            spread_of, tol = _sharp_spread, SHARP_SETTLE_REL
        else:
            spread_of, tol = _tip_spread, TIP_SETTLE_PX
        try:
            # check_identity False: this run calibrates the camera, so the active record of it
            # is not the reference. The session holds its own frames to one camera and one size.
            got, res, spread, elapsed = _settled(spec["cam"], spec["frames"], measure, spread_of, tol,
                                                 check_identity=False, what=spec["what"])
        except _V2Refusal as r:
            if failed:
                out = core.on_measure_failure(i, r.body["reason"], r.body["detail"])
                if out.get("ok"):
                    live.t_active = time.monotonic()
                else:
                    _session_drop(live)
                return 200, out
            raise
        frames = [(g[0], g[1], g[2], m) for g, m in zip(got, res)]
        out = core.on_sample(i, frames, status, {"spread_px": round(float(spread), 4),
                                                 "elapsed_s": round(elapsed, 3)})
        out.update(_frames_block(got, spread, elapsed))
        if out.get("ok"):
            live.t_active = time.monotonic()
        else:
            _session_drop(live)
        return 200, out

    return _session_call(sid, work)


def _save_calibration(fin, sid):
    """Store a finished session: the evidence frames, the record with its samples sidecar, and -
    for an ok verdict - activate it. Returns (record id, evidence entries, activated, {kind: id}).
    Under _store_lock from the first image to the last row, as _save_pick_evidence is (C7 review: a
    prune between a frame's write and its row would delete a protected-to-be image)."""
    with _store_lock:
        return _save_calibration_unlocked(fin, sid)


def _save_calibration_unlocked(fin, sid):
    """The body of _save_calibration. The caller holds _store_lock."""
    rec0 = fin["record"]
    cam = (rec0.get("camera") or {}).get("cam")
    _evidence_dirs()
    images = []
    for fr in fin["frames"]:
        img = fr["img"]
        ok, buf = cv2.imencode('.jpg', img, [int(cv2.IMWRITE_JPEG_QUALITY), CAL_JPEG_QUALITY])
        if not ok:
            raise RuntimeError("JPEG encoding of a calibration frame failed")
        jpeg = buf.tobytes()
        meta = fr.get("meta") or {}
        h, w = img.shape[:2]
        images.append({"image": _store_image(jpeg), "which": fr["which"], "i": fr["i"], "pose": fr["pose"],
                       "cam": meta.get("cam") or cam, "frame_seq": fr["seq"], "frame_num": meta.get("frame_num"),
                       "serial": meta.get("serial"), "w": int(w), "h": int(h), "bytes": len(jpeg)})
    record = dict(rec0, evidence=images)
    record["provenance"] = dict(rec0.get("provenance") or {}, software=SOFTWARE)
    # The caller holds _store_lock (see _save_calibration). It is not taken again here: the lock is not
    # re-entrant, so a second acquire on the same thread waits for itself forever.
    store = _cal_store()
    rid = store.id_of(record, fin["samples"])
    now = time.time()
    for im in images:
        # Written before the record, so no stored image is ever unprotected from pruning.
        _append_record({"t": now, "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
                        "cam": im["cam"], "kind": "calibration", "image": im["image"], "bytes": im["bytes"],
                        "width": im["w"], "height": im["h"], "outcome": "calibration",
                        "note": "%s, %s frame, stop %d" % (rec0.get("kind"), im["which"], im["pose"] + 1),
                        "cal_record": rid, "session": sid, "frame_seq": im["frame_seq"]})
    if store.save(record, fin["samples"]) != rid:
        raise RuntimeError("the record's id changed between naming it and saving it")
    activated = False
    if fin["verdict"]["level"] == "ok":
        store.activate(rid)
        activated = True
    active = store.active()
    return rid, images, activated, active


def _v2_session_finish(sid, qs, data):
    """Fit, grade and store. ok means the record was stored; verdict.level says whether it may
    be used: ok is activated now, warn waits for cal/activate, fail never is - both answer with
    reason fit_residual and its detail beside ok true, so the page can say why."""
    def work(live):
        if live.fin is None:
            live.fin = live.core.finish()
        fin = live.fin
        if fin.get("disposition") == "evidence":
            # A part on the nozzle (C7): its verdict is evidence, not a calibration. Nothing is
            # activated; the answer carries the verdict and the figures the next step needs.
            rid, crops, _row = _save_pick_evidence(fin, sid)
            _session_drop(live)
            res = fin["result"]
            # Only an ok verdict carries a correction. A reject keeps its computed correction in the
            # evidence (for the record) but not in this answer, nor in the answer's result: nothing may
            # act on a number the verdict refused (C7 review: the result used to carry them).
            applied = fin["verdict"] == "ok"
            answer_res = res if applied else dict(res, **{k: None for k in PART_CORRECTION_KEYS})
            return 200, {"ok": True, "session_id": sid, "kind": fin["kind"], "disposition": "evidence",
                         "verdict": fin["verdict"], "reason": fin["reason"], "detail": fin["detail"],
                         "r_steps": res.get("r_steps") if applied else None,
                         "gantry_add_mm": res.get("gantry_add_mm") if applied else None,
                         "rotate_deg_actual": res.get("rotate_deg_actual") if applied else None,
                         "sigma_um": res.get("sigma_um"),
                         "evidence_ids": {"record": rid, "images": [c["image"] for c in crops]},
                         "result": answer_res}
        if fin.get("disposition") == "report":
            # part_verify: the residuals, reported. Nothing is stored and nothing is corrected.
            _session_drop(live)
            return 200, {"ok": True, "session_id": sid, "kind": fin["kind"], "disposition": "report",
                         "verdict": fin["verdict"], "reason": None, "detail": {}, "result": fin["result"]}
        rid, images, activated, active = _save_calibration(fin, sid)
        _session_drop(live)
        level = fin["verdict"]["level"]
        out = {"ok": True, "session_id": sid, "record_id": rid, "kind": fin["kind"], "result": fin["result"],
               "verdict": fin["verdict"], "activated": activated, "active": active,
               "images": [im["image"] for im in images], "evidence": images}
        if level != "ok":
            out.update({"reason": "fit_residual",
                        "detail": dict(vsess.residual_detail(fin["verdict"], fin["result"]) or {}, id=rid)})
        return 200, out

    return _session_call(sid, work)


def _v2_session_cancel(sid, qs, data):
    """End the session. Idempotent: cancelling one that is already gone answers ok with
    cancelled false. It stops nothing that is moving - that is the STOP button's job."""
    global _session
    with _session_lock:
        live = _session
        if live is None or live.id != sid:
            return 200, {"ok": True, "session_id": sid, "cancelled": False}
        _session = None
    live.core.ended = live.core.ended or "cancelled"
    return 200, {"ok": True, "session_id": sid, "cancelled": True, "kind": live.core.kind}


def _v2_cal_active(qs):
    """The active record of each kind (summary, and whether it still hashes to its id), and the
    bridges the page posts to the PS server: cam_preview for the top camera, bcam_preview for
    the bottom one - from a record that verifies only. A bridge drives centerOnMark's motion and
    recover-from-mark's Set-Datum, so one whose record no longer hashes to its id is None, and
    that kind's verified false and why say so. Its result is withheld here too (null), so no
    page computes with it; cal/record/<id> still shows the whole record, marked verified false."""
    act = _active_calibration()
    store = _cal_store()
    out, usable = {"ok": True}, {}
    for kind in CAL_KINDS:
        rec = act.get(kind)
        out[kind] = None
        if rec is not None:
            ok, why = store.verify(rec["id"])
            out[kind] = dict(vsess.summary(rec), verified=ok, why=why)
            if ok:
                usable[kind] = rec
            else:
                out[kind]["result"] = None
    out["bridges"] = vsess.bridges(usable)
    return 200, out


def _v2_cal_history(qs):
    kind = _q(qs, "kind") or None
    if kind is not None and kind not in CAL_KINDS:
        raise _V2Refusal(400, "bad_request", param="kind", value=kind)
    raw = _q(qs, "limit", "30")
    try:
        limit = int(raw)
    except ValueError:
        limit = 0
    if not 1 <= limit <= 500:
        raise _V2Refusal(400, "bad_request", param="limit", value=raw)
    return 200, {"ok": True, "kind": kind, "rows": _cal_store().history(kind, limit)}


def _v2_cal_record(rid, qs):
    store = _cal_store()
    rec = store.get(rid)
    ok, why = store.verify(rid)
    return 200, {"ok": True, "id": rid, "verified": ok, "why": why,
                 "active": store.active().get(rec.get("kind")) == rid, "record": rec}


def _v2_cal_activate(qs, data):
    """Make a stored record the active one of its kind (a warn-level record needs this click).
    Refused: a fail-level record (fit_residual), one that no longer hashes to its id."""
    rid = _q(qs, "id") or data.get("id")
    if not vsess.Store.valid_id(rid):
        raise _V2Refusal(400, "bad_request", param="id", value=rid)
    with _store_lock:
        act = _cal_store().activate(rid)
    return 200, {"ok": True, "id": rid, "activated": True, "active": act}


# ---------------------------------------------------------------------------------------
# AOI: is each placed part there, where, and turned how (aoi_core.py, docs/AOI.md)
# ---------------------------------------------------------------------------------------
# After the board is finished the top camera visits every placed part and the part is judged on the
# DIFFERENCE between two pictures of the same site: one taken on the bare board before anything was
# placed (the reference) and one taken after. aoi_core does the judging; this service takes the pictures
# and keeps them. It sends no motion: the page moves the gantry and asks for a picture when it has
# arrived, exactly as for the calibration sessions.
#
#   POST /api/v2/aoi/capture  {job, role: "ref"|"post", part: {ref, k, pkg|L,W,term}, cam: {J_px_per_mm},
#                              [target_mm: [x, y], cam_offset_mm: [dx, dy]]}
#        -> a settled picture of the site, cut round the camera's axis, lossless, under aoi/<job>/;
#           target_mm (where the camera was sent) and cam_offset_mm (where its status said it stood, minus
#           the target) are stored with the picture
#   POST /api/v2/aoi/inspect  {job, part: {ref, k, pkg, rot_deg, axis0_deg, ...}, tol, neighbours, [cam_offset_mm]}
#        -> aoi_core.inspect_part on the two stored pictures; both pictures go to the evidence archive.
#           cam_offset_mm, when the request has none, is the one the post picture was stored with
#           (result.cam_offset_source: request / picture / none)
#   POST /api/v2/aoi/board    {job, expected: [{ref, k}]} -> accept / reject / review
#   GET  /api/v2/aoi/job?job= , /api/v2/aoi/jobs   what a job holds (a page that was reloaded)
#
# Refusals use the ids in V2_REASONS only; what is specific to AOI is detail.code:
#   aoi_no_reference / aoi_no_post     the picture the question needs was never taken (404 not_found)
#   aoi_reference_locked               a reference may not be re-taken once a post picture exists: it
#                                      would contain the part and every part would read "missing" (400)
#   aoi_geometry_changed               the post picture is not cut like the reference, so the two do
#                                      not line up (400)
#   aoi_reference_camera               another camera than the reference's took this picture
#                                      (409 camera_changed / image_size_changed)
#   aoi_crop_exceeds_frame             the part's crop is larger than the camera's picture (400)
#   aoi_store_corrupt                  a stored picture no longer hashes to what was recorded (500)
#   package_unsupported / aoi_scale / aoi_duplicate_expected / aoi_nothing_expected   a bad request (400)
#
# WARNING What is NOT claimed here:
#   * "Settled" means the pictures agree with each other to AOI_SETTLE_PX. A board that is moving in
#     a way that moves every picture identically cannot be seen from the pictures; and a board with no
#     texture (bare soldermask) cannot be judged for motion at all - then the settle is recorded as
#     NOT judged, the registration refuses such a site, and the verdict is "unknown".
#   * The pictures are the mean of AOI_FRAMES frames, rounded to 8 bits: derived, not a single raw
#     frame. The frame numbers they were made from are in the metadata.
#   * Nothing here is a safety function and nothing in it moves the machine. The standing residuals are
#     unchanged: a single-channel E-stop that needs a person; no external device monitoring (EDM); no
#     guard interlock; no controller- or drive-enforced travel limit; Y1/Y2 racking undetected; the
#     vendor boards acknowledge nothing, so where the gantry stood when the picture was taken is a
#     belief, and the error measured here includes it.

AOI_ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "aoi")
AOI_FRAMES = 3                  # fresh frames averaged into one picture
AOI_SETTLE_PX = 0.15            # the frames may differ by this much (phase correlation) and still be one picture
AOI_SETTLE_MIN_PEAK = 0.1       # below this correlation peak the frames have no texture to judge motion on
AOI_KEEP_JOBS = 6               # job folders kept (the newest); older ones are deleted when a new job starts
AOI_MAX_NEIGHBOURS = 200
AOI_MAX_EXPECTED = 5000
AOI_PX_MM = (0.003, 0.1)        # a plausible size of one pixel of the top camera
AOI_PNG_LEVEL = 3
AOI_JPEG_QUALITY = 95
_AOI_JOB = re.compile(r"^[A-Za-z0-9_-]{1,64}\Z")
_AOI_REF = re.compile(r"^[A-Za-z0-9_.+-]{1,48}\Z")
_aoi_lock = threading.Lock()    # a job folder's creation, pruning, results.jsonl and board.json. Not reentrant.
_aoi_software_cache = []


def _aoi_software():
    """Which code judged: sha256 of aoi_core.py and camera_service.py and the python / OpenCV / numpy versions."""
    if not _aoi_software_cache:
        files = {}
        for name, path in (("aoi_core.py", getattr(aoi, "__file__", None)), ("camera_service.py", os.path.abspath(__file__))):
            try:
                with open(path, "rb") as f:
                    files[name] = hashlib.sha256(f.read()).hexdigest()
            except Exception:
                files[name] = None
        _aoi_software_cache.append({"sha256": files, "python": sys.version.split()[0],
                                    "cv2": getattr(cv2, "__version__", None), "numpy": getattr(np, "__version__", None),
                                    "schema": getattr(aoi, "SCHEMA", None)})
    return _aoi_software_cache[0]


def _aoi_bad(param, code=None, **detail):
    """A 400 bad_request naming the parameter, and detail.code where AOI has a more precise id."""
    if code is not None:
        detail["code"] = code
    return _V2Refusal(400, "bad_request", param=param, **detail)


def _aoi_id(data, name, rx):
    v = data.get(name) if isinstance(data, dict) else None
    if not isinstance(v, str) or not rx.match(v):
        raise _V2Refusal(400, "bad_request", param=name, value=v if isinstance(v, str) and len(v) <= 80 else None)
    return v


def _aoi_int(data, name, lo, hi):
    v = data.get(name) if isinstance(data, dict) else None
    if isinstance(v, bool) or not isinstance(v, int) or not lo <= v <= hi:
        raise _V2Refusal(400, "bad_request", param=name, value=v if isinstance(v, (int, float, str)) else None)
    return v


def _aoi_num(v, name, lo, hi):
    """A finite JSON number in [lo, hi] (a boolean or a string is not one)."""
    if isinstance(v, bool) or not isinstance(v, (int, float)) or not (math.isfinite(v) and lo <= v <= hi):
        raise _V2Refusal(400, "bad_request", param=name, value=v if isinstance(v, (int, float, str)) else None)
    return float(v)


def _aoi_J(cam):
    """The 2x2 px-per-machine-mm matrix of the request's cam, checked to be a real camera's."""
    raw = cam.get("J_px_per_mm") if isinstance(cam, dict) else None
    if (isinstance(raw, (list, tuple)) and len(raw) == 2 and all(isinstance(r, (list, tuple)) and len(r) == 2 for r in raw)):
        flat = [x for r in raw for x in r]
    elif isinstance(raw, (list, tuple)) and len(raw) == 4:
        flat = list(raw)
    else:
        raise _aoi_bad("cam.J_px_per_mm")
    vals = [_aoi_num(x, "cam.J_px_per_mm", -1e5, 1e5) for x in flat]
    J = np.array(vals, dtype=np.float64).reshape(2, 2)
    det = abs(float(J[0, 0] * J[1, 1] - J[0, 1] * J[1, 0]))
    if det <= 0.0:
        raise _aoi_bad("cam.J_px_per_mm", "aoi_scale")
    px = aoi.pixel_size_mm(J)
    if not (AOI_PX_MM[0] <= px <= AOI_PX_MM[1]):
        raise _aoi_bad("cam.J_px_per_mm", "aoi_scale", px_mm=round(px, 6), lo=AOI_PX_MM[0], hi=AOI_PX_MM[1])
    return J


def _aoi_pair(raw, name, lim):
    """An optional [x, y] of finite numbers within +-lim (mm), as a tuple; None when absent."""
    if raw is None:
        return None
    if not isinstance(raw, (list, tuple)) or len(raw) != 2:
        raise _V2Refusal(400, "bad_request", param=name, value=None)
    return (_aoi_num(raw[0], name, -lim, lim), _aoi_num(raw[1], name, -lim, lim))


def _aoi_stored_offset(meta):
    """The camera offset a picture was stored with: ((dx, dy), True), or ((0, 0), False) when it has none that can be used."""
    v = meta.get("cam_offset_mm")
    if (isinstance(v, list) and len(v) == 2 and all(isinstance(x, (int, float)) and not isinstance(x, bool)
                                                    and math.isfinite(x) and abs(x) <= 5.0 for x in v)):
        return (float(v[0]), float(v[1])), True
    return (0.0, 0.0), False


def _aoi_key(ref, k):
    return "%s__%d" % (ref, k)


def _aoi_part(data):
    """The request's part, cleaned: {ref, k, pkg, L, W, term} (the resolved geometry, always explicit)."""
    part = data.get("part")
    if not isinstance(part, dict):
        raise _V2Refusal(400, "bad_request", param="part", value=None)
    ref = _aoi_id(part, "ref", _AOI_REF)
    k = _aoi_int(part, "k", 0, 9999)
    spec, why = aoi.resolve_part(part)
    if spec is None:
        raise _aoi_bad("part", why or "package_unsupported", pkg=part.get("pkg") if isinstance(part.get("pkg"), str) else None)
    return {"ref": ref, "k": k, "pkg": spec["pkg"], "L": spec["L"], "W": spec["W"], "term": spec["term"]}


def _aoi_png(img):
    ok, buf = cv2.imencode(".png", img, [int(cv2.IMWRITE_PNG_COMPRESSION), AOI_PNG_LEVEL])
    if not ok:
        raise RuntimeError("PNG encoding of an AOI picture failed")
    return buf.tobytes()


def _aoi_write(path, data):
    """Write to a temporary name and rename: a crash cannot leave a truncated file under a real name."""
    tmp = path + ".part"
    with open(tmp, "wb") as f:
        f.write(data)
    os.replace(tmp, path)


def _aoi_read_json(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def _aoi_job_dir(job):
    return os.path.join(AOI_ROOT, job)


def _aoi_meta(job, folder, key):
    """The stored metadata of one picture, or None when it was never taken. A file that exists and cannot be
    read RAISES: a picture that cannot be vouched for must not pass for one that was not taken."""
    path = os.path.join(_aoi_job_dir(job), folder, key + ".json")
    if not os.path.exists(path):
        return None
    meta = _aoi_read_json(path)
    if not isinstance(meta, dict):
        raise ValueError("%s is not a JSON object" % path)
    return meta


def _aoi_load_picture(job, folder, key, meta):
    """The stored picture as a uint8 array, checked against the hash recorded when it was taken."""
    path = os.path.join(_aoi_job_dir(job), folder, key + ".png")
    with open(path, "rb") as f:
        blob = f.read()
    if hashlib.sha256(blob).hexdigest() != meta.get("sha256"):
        raise _V2Refusal(500, "internal_error", code="aoi_store_corrupt", file=os.path.join(folder, key + ".png"))
    img = cv2.imdecode(np.frombuffer(blob, np.uint8), cv2.IMREAD_UNCHANGED)
    if img is None or img.ndim != 2 or img.dtype != np.uint8:
        raise _V2Refusal(500, "internal_error", code="aoi_store_corrupt", file=os.path.join(folder, key + ".png"))
    return img, blob


def _aoi_prune_jobs(keep):
    """Delete all but the newest AOI_KEEP_JOBS job folders (and never `keep`). A job folder holds the lossless
    pictures, which are the bulk; what the evidence archive holds of a judged part (two JPEGs and a row) is not
    touched. Under _aoi_lock."""
    try:
        names = [n for n in os.listdir(AOI_ROOT) if _AOI_JOB.match(n) and os.path.isdir(os.path.join(AOI_ROOT, n))]
    except Exception:
        return []
    stamped = []
    for n in names:
        try:
            t = float(_aoi_read_json(os.path.join(AOI_ROOT, n, "job.json")).get("t", 0.0))
        except Exception:
            t = 0.0
        stamped.append((t, n))
    stamped.sort(reverse=True)
    gone = []
    for _t, n in stamped[AOI_KEEP_JOBS:]:
        if n == keep:
            continue
        shutil.rmtree(os.path.join(AOI_ROOT, n), ignore_errors=True)
        gone.append(n)
    return gone


def _aoi_grab():
    """AOI_FRAMES fresh, agreeing frames of the top camera: (frames, info). The frames must agree with each other
    to AOI_SETTLE_PX (phase correlation on the middle of the picture) or, for at most SETTLE_TIMEOUT_S, new ones
    are taken - then not_settled. A frame set with no texture to correlate on is accepted and says so
    (info.settle.judged 0): the registration refuses such a site later. Camera problems are _fresh_frames's."""
    t0 = time.monotonic()
    while True:
        got = _fresh_frames("top", AOI_FRAMES)
        imgs = [g[1] for g in got]
        spread, judged = 0.0, 0
        for im in imgs[1:]:
            s = aoi.frame_shift(imgs[0], im)
            if math.isfinite(s["px"]) and s["peak"] >= AOI_SETTLE_MIN_PEAK:
                judged += 1
                spread = max(spread, s["px"])
        elapsed = time.monotonic() - t0
        if spread <= AOI_SETTLE_PX:
            last = got[-1][2]
            return imgs, {"w": last.get("w"), "h": last.get("h"), "serial": last.get("serial"),
                          "frame_seqs": [g[0] for g in got], "frame_nums": [g[2].get("frame_num") for g in got],
                          "exposure": last.get("exposure"), "gain": last.get("gain"),
                          "settle": {"judged": judged, "spread_px": round(spread, 4), "tol_px": AOI_SETTLE_PX,
                                     "frames": len(got), "elapsed_ms": round(elapsed * 1000.0, 1)}}
        if elapsed >= SETTLE_TIMEOUT_S:
            raise _V2Refusal(200, "not_settled", cam="top", t=round(elapsed, 2), spread=round(spread, 3),
                             tol=AOI_SETTLE_PX)


def _aoi_box(w, h, L, J):
    """The crop round the camera's axis: the frame's centre ((w-1)/2, (h-1)/2) is the crop's centre, so a side has
    the frame's parity. Refused when it does not fit the frame."""
    half = aoi.crop_half_px(L, J)
    sx, sy = 2 * half + (w % 2), 2 * half + (h % 2)
    if sx > w or sy > h:
        raise _aoi_bad("part", "aoi_crop_exceeds_frame", crop_w=sx, crop_h=sy, w=w, h=h)
    return {"x0": (w - sx) // 2, "y0": (h - sy) // 2, "w": sx, "h": sy}


def _aoi_same_J(a, b):
    return bool(np.allclose(np.asarray(a, dtype=np.float64), np.asarray(b, dtype=np.float64), rtol=1e-6, atol=1e-9))


def _v2_aoi_capture(qs, data):
    """One settled picture of a site, for the reference (role ref, before anything is placed) or for the
    inspection (role post, after the board is finished). Cut round the camera's axis, so the part's programmed
    place is the crop's centre, and stored lossless with its metadata."""
    job = _aoi_id(data, "job", _AOI_JOB)
    role = data.get("role")
    if role not in ("ref", "post"):
        raise _V2Refusal(400, "bad_request", param="role", value=role if isinstance(role, str) and len(role) <= 20 else None)
    p = _aoi_part(data)
    J = _aoi_J(data.get("cam"))
    # Where the page sent the camera, and where its status said the camera stood: stored with the picture, so a
    # job that is judged again later (other tolerances, another long-axis convention) keeps its camera offset.
    target = _aoi_pair(data.get("target_mm"), "target_mm", 1000.0)
    cam_off = _aoi_pair(data.get("cam_offset_mm"), "cam_offset_mm", 5.0)
    key = _aoi_key(p["ref"], p["k"])
    ref_meta = _aoi_meta(job, "refs", key)
    if role == "post" and ref_meta is None:
        raise _V2Refusal(404, "not_found", code="aoi_no_reference", job=job, key=key)
    if role == "ref" and _aoi_meta(job, "posts", key) is not None:
        raise _aoi_bad("role", "aoi_reference_locked", job=job, key=key)
    imgs, info = _aoi_grab()
    w, h = info["w"], info["h"]
    box = _aoi_box(w, h, p["L"], J)
    # The camera that took this picture is the one that took the job's others.
    jd = _aoi_job_dir(job)
    job_meta = None
    if os.path.exists(os.path.join(jd, "job.json")):
        job_meta = _aoi_read_json(os.path.join(jd, "job.json"))
    against = ref_meta if ref_meta is not None else job_meta
    if against is not None:
        if against.get("serial") != info["serial"]:
            raise _V2Refusal(409, "camera_changed", cam="top", serial=info["serial"], cal_serial=against.get("serial"),
                             record=None, code="aoi_reference_camera", job=job)
        if (against.get("w"), against.get("h")) != (w, h):
            raise _V2Refusal(409, "image_size_changed", cam="top", w=w, h=h, cw=against.get("w"), ch=against.get("h"),
                             record=None, code="aoi_reference_camera", job=job)
    if role == "post":
        if ref_meta.get("box") != box or not _aoi_same_J(ref_meta.get("J_px_per_mm"), J):
            raise _aoi_bad("cam", "aoi_geometry_changed", job=job, key=key, box=box, ref_box=ref_meta.get("box"))
    crops = [im[box["y0"]:box["y0"] + box["h"], box["x0"]:box["x0"] + box["w"]] for im in imgs]
    mean = np.clip(np.rint(np.mean(np.stack(crops, 0).astype(np.float32), axis=0)), 0, 255).astype(np.uint8)
    blob = _aoi_png(mean)
    now = time.time()
    meta = {"schema": "smt-aoi-picture/1", "job": job, "role": role, "ref": p["ref"], "k": p["k"], "key": key,
            "t": now, "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
            "sha256": hashlib.sha256(blob).hexdigest(), "bytes": len(blob), "box": box, "w": w, "h": h,
            "serial": info["serial"], "frame_seqs": info["frame_seqs"], "frame_nums": info["frame_nums"],
            "exposure": info["exposure"], "gain": info["gain"], "settle": info["settle"],
            "J_px_per_mm": J.tolist(), "part": {k2: p[k2] for k2 in ("pkg", "L", "W", "term")},
            "target_mm": None if target is None else list(target),
            "cam_offset_mm": None if cam_off is None else list(cam_off)}
    meta = json.loads(vcore.canonical_json(meta))
    folder = "refs" if role == "ref" else "posts"
    with _aoi_lock:
        os.makedirs(os.path.join(jd, "refs"), exist_ok=True)
        os.makedirs(os.path.join(jd, "posts"), exist_ok=True)
        if job_meta is None:
            _aoi_write(os.path.join(jd, "job.json"), json.dumps(
                {"schema": "smt-aoi-job/1", "job": job, "t": now, "iso": meta["iso"], "serial": info["serial"],
                 "w": w, "h": h}).encode("utf-8"))
            _aoi_prune_jobs(job)
        _aoi_write(os.path.join(jd, folder, key + ".png"), blob)
        _aoi_write(os.path.join(jd, folder, key + ".json"), json.dumps(meta, sort_keys=True).encode("utf-8"))
    return 200, {"ok": True, "job": job, "role": role, "ref": p["ref"], "k": p["k"], "key": key, "picture": meta}


def _v2_aoi_capture_fov(qs, data):
    """Capture ONE settled full-res 6MP top-camera frame and slice lossless AOI crops for multiple parts inside the FOV.
    Each part stores the exact same schema as _v2_aoi_capture (plus fov_crop=True and sub-pixel cam_offset_mm),
    so /api/v2/aoi/inspect, /api/v2/aoi/board and the standard AOI table work unchanged."""
    job = _aoi_id(data, "job", _AOI_JOB)
    role = data.get("role")
    if role not in ("ref", "post"):
        raise _V2Refusal(400, "bad_request", param="role", value=role if isinstance(role, str) and len(role) <= 20 else None)
    J = _aoi_J(data.get("cam"))
    Ji = np.linalg.inv(J)
    cam_xy = _aoi_pair(data.get("cam_xy_mm"), "cam_xy_mm", 2000.0)
    if cam_xy is None:
        raise _aoi_bad("cam_xy_mm")
    raw_parts = data.get("parts")
    if not isinstance(raw_parts, list) or not raw_parts or len(raw_parts) > 120:
        raise _aoi_bad("parts")

    parsed = []
    for item in raw_parts:
        if not isinstance(item, dict):
            raise _aoi_bad("parts")
        p = _aoi_part(item)
        t_mm = _aoi_pair(item.get("target_mm"), "target_mm", 2000.0)
        if t_mm is None:
            raise _aoi_bad("target_mm")
        parsed.append((p, t_mm))

    imgs, info = _aoi_grab()
    w, h = info["w"], info["h"]
    cx, cy = 0.5 * (w - 1), 0.5 * (h - 1)
    jd = _aoi_job_dir(job)
    job_meta = _aoi_read_json(os.path.join(jd, "job.json")) if os.path.exists(os.path.join(jd, "job.json")) else None
    if job_meta is not None:
        if job_meta.get("serial") != info["serial"]:
            raise _V2Refusal(409, "camera_changed", cam="top", serial=info["serial"], cal_serial=job_meta.get("serial"),
                             record=None, code="aoi_reference_camera", job=job)
        if (job_meta.get("w"), job_meta.get("h")) != (w, h):
            raise _V2Refusal(409, "image_size_changed", cam="top", w=w, h=h, cw=job_meta.get("w"), ch=job_meta.get("h"),
                             record=None, code="aoi_reference_camera", job=job)

    full_mean = np.clip(np.rint(np.mean(np.stack(imgs, 0).astype(np.float32), axis=0)), 0, 255).astype(np.uint8)
    now = time.time()
    iso = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
    folder = "refs" if role == "ref" else "posts"
    captured = []
    to_write = []
    for p, t_mm in parsed:
        key = _aoi_key(p["ref"], p["k"])
        ref_meta = _aoi_meta(job, "refs", key)
        if role == "post" and ref_meta is None:
            captured.append({"ref": p["ref"], "k": p["k"], "key": key, "ok": False, "reason": "aoi_no_reference"})
            continue
        if role == "ref" and _aoi_meta(job, "posts", key) is not None:
            captured.append({"ref": p["ref"], "k": p["k"], "key": key, "ok": False, "reason": "aoi_reference_locked"})
            continue
        half = aoi.crop_half_px(p["L"], J)
        sx, sy = 2 * half + (w % 2), 2 * half + (h % 2)
        if role == "post":
            rb = ref_meta.get("box") or {}
            if rb.get("w") != sx or rb.get("h") != sy or not _aoi_same_J(ref_meta.get("J_px_per_mm"), J):
                captured.append({"ref": p["ref"], "k": p["k"], "key": key, "ok": False, "reason": "aoi_geometry_changed"})
                continue
        d_mm = np.array([t_mm[0] - cam_xy[0], t_mm[1] - cam_xy[1]], dtype=np.float64)
        u_p, v_p = cx + float(J[0, 0] * d_mm[0] + J[0, 1] * d_mm[1]), cy + float(J[1, 0] * d_mm[0] + J[1, 1] * d_mm[1])
        x0 = int(round(u_p - 0.5 * (sx - 1)))
        y0 = int(round(v_p - 0.5 * (sy - 1)))
        if x0 < 0 or y0 < 0 or x0 + sx > w or y0 + sy > h:
            captured.append({"ref": p["ref"], "k": p["k"], "key": key, "ok": False, "reason": "outside_fov"})
            continue
        crop = full_mean[y0:y0 + sy, x0:x0 + sx]
        blob = _aoi_png(crop)
        u_crop_c, v_crop_c = x0 + 0.5 * (sx - 1), y0 + 0.5 * (sy - 1)
        off_mm = Ji @ np.array([u_crop_c - u_p, v_crop_c - v_p], dtype=np.float64)
        box = {"x0": x0, "y0": y0, "w": sx, "h": sy}
        meta = {"schema": "smt-aoi-picture/1", "job": job, "role": role, "ref": p["ref"], "k": p["k"], "key": key,
                "t": now, "iso": iso, "sha256": hashlib.sha256(blob).hexdigest(), "bytes": len(blob),
                "box": box, "w": w, "h": h, "fov_crop": True, "station_mm": [round(cam_xy[0], 4), round(cam_xy[1], 4)],
                "serial": info["serial"], "frame_seqs": info["frame_seqs"], "frame_nums": info["frame_nums"],
                "exposure": info["exposure"], "gain": info["gain"], "settle": info["settle"],
                "J_px_per_mm": J.tolist(), "part": {k2: p[k2] for k2 in ("pkg", "L", "W", "term")},
                "target_mm": [round(t_mm[0], 4), round(t_mm[1], 4)],
                "cam_offset_mm": [round(float(off_mm[0]), 5), round(float(off_mm[1]), 5)]}
        meta = json.loads(vcore.canonical_json(meta))
        to_write.append((key, blob, meta))
        captured.append({"ref": p["ref"], "k": p["k"], "key": key, "ok": True, "cam_offset_mm": meta["cam_offset_mm"]})

    if to_write:
        with _aoi_lock:
            os.makedirs(os.path.join(jd, "refs"), exist_ok=True)
            os.makedirs(os.path.join(jd, "posts"), exist_ok=True)
            if job_meta is None:
                _aoi_write(os.path.join(jd, "job.json"), json.dumps(
                    {"schema": "smt-aoi-job/1", "job": job, "t": now, "iso": iso, "serial": info["serial"],
                     "w": w, "h": h}).encode("utf-8"))
                _aoi_prune_jobs(job)
            for key, blob, meta in to_write:
                _aoi_write(os.path.join(jd, folder, key + ".png"), blob)
                _aoi_write(os.path.join(jd, folder, key + ".json"), json.dumps(meta, sort_keys=True).encode("utf-8"))
    return 200, {"ok": True, "job": job, "role": role, "saved": len(to_write), "total": len(parsed), "captured": captured, "settle": info["settle"]}


def _aoi_tol(raw):
    if raw is None:
        return None
    if not isinstance(raw, dict):
        raise _V2Refusal(400, "bad_request", param="tol", value=None)
    out = {}
    for name, lo, hi in (("pos_mm", 0.005, 2.0), ("ang_deg", 0.1, 45.0), ("size_rel", 0.02, 0.5)):
        if raw.get(name) is not None:
            out[name] = _aoi_num(raw[name], "tol." + name, lo, hi)
    return out


def _aoi_neighbours(raw, half_mm):
    """The other parts' programmed places (machine mm from this part's), cleaned, and only those that can reach
    the crop - at most AOI_MAX_NEIGHBOURS of them, the nearest."""
    if raw is None:
        return []
    if not isinstance(raw, list) or len(raw) > AOI_MAX_EXPECTED:
        raise _V2Refusal(400, "bad_request", param="neighbours", value=None)
    out = []
    for nb in raw:
        if not isinstance(nb, dict):
            raise _V2Refusal(400, "bad_request", param="neighbours", value=None)
        x = _aoi_num(nb.get("x"), "neighbours.x", -1000.0, 1000.0)
        y = _aoi_num(nb.get("y"), "neighbours.y", -1000.0, 1000.0)
        ang = _aoi_num(nb.get("ang", 0.0), "neighbours.ang", -3600.0, 3600.0)
        L = _aoi_num(nb.get("L"), "neighbours.L", 0.05, 100.0)
        W = _aoi_num(nb.get("W"), "neighbours.W", 0.05, 100.0)
        d = math.hypot(x, y)
        if d <= math.sqrt(2.0) * half_mm + L:
            out.append((d, {"x": x, "y": y, "ang": ang, "L": L, "W": W}))
    out.sort(key=lambda t: t[0])
    return [nb for _d, nb in out[:AOI_MAX_NEIGHBOURS]]


def _aoi_compact(row):
    """What a page needs of a stored result to draw its table row (the full result stays in results.jsonl)."""
    res = row.get("result") or {}
    off, ang, sz = res.get("offset_mm") or {}, res.get("angle") or {}, res.get("size") or {}
    return {"ref": row.get("ref"), "k": row.get("k"), "t": row.get("t"), "verdict": res.get("verdict"),
            "code": res.get("code"), "present": res.get("present"),
            "offset_mm": {"x": off.get("x"), "y": off.get("y"), "r": off.get("r"), "sigma": off.get("sigma")} if off else None,
            "angle": {"error_deg": ang.get("error_deg"), "sigma_deg": ang.get("sigma_deg")} if ang else None,
            "size": {"len_mm": sz.get("len_mm"), "wid_mm": sz.get("wid_mm")} if sz else None,
            "evidence": row.get("evidence"), "notes": res.get("notes")}


def _aoi_rows(job):
    """Every row of the job's results.jsonl, in order. An unreadable line is skipped and counted."""
    path = os.path.join(_aoi_job_dir(job), "results.jsonl")
    rows, bad = [], 0
    if not os.path.exists(path):
        return rows, bad
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                r = json.loads(line)
            except Exception:
                bad += 1
                continue
            if isinstance(r, dict) and isinstance(r.get("result"), dict):
                rows.append(r)
            else:
                bad += 1
    return rows, bad


def _aoi_current(job):
    """{key: last row} of the results that are about the pictures a key holds NOW: a result of an earlier
    picture (a post re-taken, a reference re-taken) is stale and is not counted. Returns (current, stale keys)."""
    rows, _bad = _aoi_rows(job)
    last = {}
    for r in rows:
        last[(r.get("ref"), r.get("k"))] = r
    cur, stale = {}, []
    for (ref, k), r in last.items():
        key = _aoi_key(ref, k) if isinstance(ref, str) and isinstance(k, int) else None
        try:
            rm = _aoi_meta(job, "refs", key) if key else None
            pm = _aoi_meta(job, "posts", key) if key else None
        except Exception:
            rm = pm = None
        if rm and pm and rm.get("sha256") == r.get("ref_sha256") and pm.get("sha256") == r.get("post_sha256"):
            cur[(ref, k)] = r
        else:
            stale.append({"ref": ref, "k": k})
    return cur, stale


def _aoi_evidence(job, key, p, res, ref_img, post_img, ref_sha, post_sha):
    """Both pictures as JPEGs in the evidence archive, and one row naming them, under _store_lock. A pass is
    outcome "ok" (its images may be evicted under the budget); a fail or an unknown is not (never evicted)."""
    ids = {}
    with _store_lock:
        _evidence_dirs()
        digests, nbytes = [], 0
        for im in (ref_img, post_img):
            ok, buf = cv2.imencode(".jpg", im, [int(cv2.IMWRITE_JPEG_QUALITY), AOI_JPEG_QUALITY])
            if not ok:
                raise RuntimeError("JPEG encoding of an AOI picture failed")
            b = buf.tobytes()
            digests.append(_store_image(b))
            nbytes += len(b)
        body = {"job": job, "key": key, "ref_sha256": ref_sha, "post_sha256": post_sha, "result": res,
                "software": _aoi_software()}
        rid = vcore.record_id("aoi_part", body)
        verdict = res.get("verdict")
        now = time.time()
        row = {"t": now, "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)), "cam": "top",
               "kind": "post_place", "image": digests[1], "crops": digests, "bytes": nbytes,
               "width": int(post_img.shape[1]), "height": int(post_img.shape[0]),
               "outcome": "ok" if verdict == "pass" else ("aoi_fail" if verdict == "fail" else "aoi_unknown"),
               "refdes": p["ref"], "scale_source": "aoi_camera_J", "evidence_id": rid, "aoi_job": job,
               "note": "AOI %s: %s" % (verdict, res.get("code")), "aoi": body}
        row = json.loads(vcore.canonical_json(row))
        _append_record(row)
        ids = {"id": rid, "ref": digests[0], "post": digests[1]}
    return ids


def _v2_aoi_inspect(qs, data):
    """Judge one part on its two stored pictures: is it there, where, turned how. The answer is ok true with the
    verdict inside result (ok says the inspection ran). The pictures go to the evidence archive and the result to
    the job's results.jsonl, so the board's verdict can be made from what was stored rather than from what a page
    remembers."""
    job = _aoi_id(data, "job", _AOI_JOB)
    p = _aoi_part(data)
    key = _aoi_key(p["ref"], p["k"])
    rm = _aoi_meta(job, "refs", key)
    if rm is None:
        raise _V2Refusal(404, "not_found", code="aoi_no_reference", job=job, key=key)
    pm = _aoi_meta(job, "posts", key)
    if pm is None:
        raise _V2Refusal(404, "not_found", code="aoi_no_post", job=job, key=key)
    if rm.get("serial") != pm.get("serial"):
        raise _V2Refusal(409, "camera_changed", cam="top", serial=pm.get("serial"), cal_serial=rm.get("serial"),
                         record=None, code="aoi_reference_camera", job=job)
    if (rm.get("w"), rm.get("h")) != (pm.get("w"), pm.get("h")):
        raise _V2Refusal(409, "image_size_changed", cam="top", w=pm.get("w"), h=pm.get("h"), cw=rm.get("w"),
                         ch=rm.get("h"), record=None, code="aoi_reference_camera", job=job)
    rb, pb = rm.get("box") or {}, pm.get("box") or {}
    same_box = (rb.get("w") == pb.get("w") and rb.get("h") == pb.get("h")) if (rm.get("fov_crop") or pm.get("fov_crop")) else (rm.get("box") == pm.get("box"))
    if not same_box or not _aoi_same_J(rm.get("J_px_per_mm"), pm.get("J_px_per_mm")):
        raise _aoi_bad("cam", "aoi_geometry_changed", job=job, key=key, box=pm.get("box"), ref_box=rm.get("box"))
    J = np.array(pm["J_px_per_mm"], dtype=np.float64).reshape(2, 2)
    if data.get("cam") is not None and not _aoi_same_J(_aoi_J(data.get("cam")), J):
        raise _aoi_bad("cam", "aoi_geometry_changed", job=job, key=key)
    rot = _aoi_num(data["part"].get("rot_deg", 0.0), "part.rot_deg", -3600.0, 3600.0)
    axis0 = _aoi_num(data["part"].get("axis0_deg", 0.0), "part.axis0_deg", -360.0, 360.0)
    tol = _aoi_tol(data.get("tol"))
    nbs = _aoi_neighbours(data.get("neighbours"), aoi.crop_half_mm(p["L"]))
    # The camera offset: the request's if it gives one, else the one the post picture was stored with, else none.
    co = _aoi_pair(data.get("cam_offset_mm"), "cam_offset_mm", 5.0)
    if co is not None:
        co_source = "request"
    else:
        co, stored = _aoi_stored_offset(pm)
        co_source = "picture" if stored else "none"
    ref_img, _rb = _aoi_load_picture(job, "refs", key, rm)
    post_img, _pb = _aoi_load_picture(job, "posts", key, pm)
    part = {"ref": p["ref"], "k": p["k"], "pkg": p["pkg"], "L": p["L"], "W": p["W"], "term": p["term"],
            "rot_deg": rot, "axis0_deg": axis0}
    t0 = time.monotonic()
    res = aoi.inspect_part(ref_img, post_img, part, {"J_px_per_mm": J}, tol=tol, neighbours=nbs, cam_offset_mm=co)
    elapsed = time.monotonic() - t0
    res = json.loads(vcore.canonical_json(res))
    res["elapsed_ms"] = round(elapsed * 1000.0, 1)
    res["cam_offset_source"] = co_source
    res["capture"] = {"ref": {k2: rm.get(k2) for k2 in ("sha256", "t", "frame_seqs", "exposure", "gain", "settle")},
                      "post": {k2: pm.get(k2) for k2 in ("sha256", "t", "frame_seqs", "exposure", "gain", "settle")}}
    if rm.get("exposure") != pm.get("exposure") or rm.get("gain") != pm.get("gain"):
        res.setdefault("notes", []).append("exposure or gain differ between the reference and the picture after "
                                           "placing; the registration fits a gain and an offset, the result stands")
    if rm.get("exposure") is None or pm.get("exposure") is None:
        res.setdefault("notes", []).append("the camera's exposure is automatic: the two pictures may differ in "
                                           "brightness, which the registration absorbs up to its gain limit")
    evidence = None
    evidence_error = None
    try:
        evidence = _aoi_evidence(job, key, p, res, ref_img, post_img, rm["sha256"], pm["sha256"])
    except Exception as e:
        evidence_error = "%s: %s" % (type(e).__name__, e)
    now = time.time()
    row = {"schema": "smt-aoi-row/1", "t": now, "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
           "job": job, "key": key, "ref": p["ref"], "k": p["k"], "ref_sha256": rm["sha256"], "post_sha256": pm["sha256"],
           "result": res, "evidence": evidence, "evidence_error": evidence_error, "software": _aoi_software()}
    row = json.loads(vcore.canonical_json(row))
    with _aoi_lock:
        with open(os.path.join(_aoi_job_dir(job), "results.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps(row, ensure_ascii=False, sort_keys=True) + "\n")
    out = {"ok": True, "job": job, "key": key, "verdict": res.get("verdict"), "code": res.get("code"), "result": res,
           "evidence": evidence}
    if evidence_error:
        out["evidence_error"] = evidence_error
    return 200, out


def _v2_aoi_board(qs, data):
    """The board's verdict from what is stored: accept only when EVERY expected part has a result, of the pictures
    it holds now, that passed. expected is required and non-empty - a verdict made from "whatever was inspected"
    would accept a board whose parts were never looked at."""
    job = _aoi_id(data, "job", _AOI_JOB)
    raw = data.get("expected")
    if not isinstance(raw, list) or not raw:
        raise _aoi_bad("expected", "aoi_nothing_expected")
    if len(raw) > AOI_MAX_EXPECTED:
        raise _aoi_bad("expected", None, max=AOI_MAX_EXPECTED)
    expected, seen = [], set()
    for e in raw:
        if not isinstance(e, dict):
            raise _V2Refusal(400, "bad_request", param="expected", value=None)
        ref, k = _aoi_id(e, "ref", _AOI_REF), _aoi_int(e, "k", 0, 9999)
        if (ref, k) in seen:
            raise _aoi_bad("expected", "aoi_duplicate_expected", ref=ref, k=k)
        seen.add((ref, k))
        expected.append({"ref": ref, "k": k})
    if not os.path.isdir(_aoi_job_dir(job)):
        raise _V2Refusal(404, "not_found", code="aoi_no_reference", job=job)
    cur, stale = _aoi_current(job)
    verdict = aoi.board_verdict([r["result"] for r in cur.values()], expected)
    verdict = json.loads(vcore.canonical_json(verdict))
    verdict["stale"] = stale
    now = time.time()
    doc = {"schema": "smt-aoi-board/1", "job": job, "t": now, "iso": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now)),
           "verdict": verdict, "expected": expected, "software": _aoi_software()}
    with _aoi_lock:
        _aoi_write(os.path.join(_aoi_job_dir(job), "board.json"),
                   json.dumps(json.loads(vcore.canonical_json(doc)), sort_keys=True).encode("utf-8"))
    return 200, {"ok": True, "job": job, "board": verdict, "t": now}


def _v2_aoi_job(qs):
    """What a job holds, for a page that was reloaded: the pictures taken, the current result of each part and the
    board's verdict if one was made."""
    job = _q(qs, "job")
    if not isinstance(job, str) or not _AOI_JOB.match(job):
        raise _V2Refusal(400, "bad_request", param="job", value=job if isinstance(job, str) and len(job) <= 80 else None)
    jd = _aoi_job_dir(job)
    if not os.path.isdir(jd):
        raise _V2Refusal(404, "not_found", code="aoi_no_reference", job=job)
    pics = {}
    for folder in ("refs", "posts"):
        d = os.path.join(jd, folder)
        names = sorted(n[:-5] for n in os.listdir(d) if n.endswith(".json")) if os.path.isdir(d) else []
        for key in names:
            m = _aoi_meta(job, folder, key)
            if m:
                pics.setdefault(key, {})[folder[:-1]] = {k2: m.get(k2) for k2 in ("ref", "k", "t", "sha256", "exposure", "gain", "settle")}
    cur, stale = _aoi_current(job)
    board = None
    if os.path.exists(os.path.join(jd, "board.json")):
        board = _aoi_read_json(os.path.join(jd, "board.json"))
    job_meta = _aoi_read_json(os.path.join(jd, "job.json")) if os.path.exists(os.path.join(jd, "job.json")) else None
    return 200, {"ok": True, "job": job, "meta": job_meta, "pictures": pics,
                 "results": [_aoi_compact(r) for r in cur.values()], "stale": stale, "board": board}


def _aoi_count(jd, sub):
    d = os.path.join(jd, sub)
    return len([f for f in os.listdir(d) if f.endswith(".json")]) if os.path.isdir(d) else 0


def _v2_aoi_jobs(qs):
    """The job folders kept, newest first."""
    out = []
    try:
        names = [n for n in os.listdir(AOI_ROOT) if _AOI_JOB.match(n) and os.path.isdir(os.path.join(AOI_ROOT, n))]
    except Exception:
        names = []
    for n in names:
        try:
            m = _aoi_read_json(os.path.join(AOI_ROOT, n, "job.json"))
        except Exception:
            m = {}
        jd = os.path.join(AOI_ROOT, n)
        out.append({"job": n, "t": m.get("t"), "iso": m.get("iso"), "refs": _aoi_count(jd, "refs"),
                    "posts": _aoi_count(jd, "posts"), "board": os.path.exists(os.path.join(jd, "board.json"))})
    out.sort(key=lambda r: r.get("t") or 0.0, reverse=True)
    # The packages aoi_core knows (their bodies, and the tolerance a part of each is judged against unless the
    # caller gives one), so the page does not copy the numbers.
    pk = {}
    for name, dims in aoi.CHIPS.items():
        spec, _why = aoi.resolve_part({"pkg": name})
        pk[name] = {"L": dims["L"], "W": dims["W"], "term": dims["term"], "tol": aoi.tolerances(spec)}
    return 200, {"ok": True, "jobs": out, "keep": AOI_KEEP_JOBS, "packages": pk, "crop_min_half_mm": aoi.CROP_MIN_HALF_MM,
                 "software": _aoi_software()}


def detect_feeder_pocket(gray, raw=None, px_per_mm=18.0, search_mm=4.5, mode="auto"):
    """Detect the exact centre of an SMT tape feeder pick pocket (or loaded SMD component inside it)
    under the top camera, rejecting circular tape sprocket holes (~1.5 mm diameter).
    Uses full-resolution 6MP raw frame when available, returning offsets in 960x640 preview pixels
    to match the calibrated top-camera Jacobian (cam_xx, cam_xy, cam_yx, cam_yy)."""
    use = None
    scale = 1.0
    if raw is not None and raw.ndim >= 2:
        use = cv2.cvtColor(raw, cv2.COLOR_BGR2GRAY) if raw.ndim == 3 else raw
        pw = gray.shape[1] if (gray is not None and gray.ndim >= 2) else 960
        scale = float(use.shape[1]) / max(1.0, float(pw))
    elif gray is not None and gray.ndim >= 2:
        use = cv2.cvtColor(gray, cv2.COLOR_BGR2GRAY) if gray.ndim == 3 else gray
        scale = 1.0
    if use is None or use.shape[0] < 64 or use.shape[1] < 64:
        return {"detected": False, "reason": "no_image"}

    h, w = use.shape[:2]
    cx, cy = 0.5 * (w - 1), 0.5 * (h - 1)
    ppm_prev = max(4.0, min(80.0, float(px_per_mm)))
    ppm = ppm_prev * scale
    s_mm = max(1.5, min(8.0, float(search_mm)))
    rad = int(round(s_mm * ppm))
    x0 = max(0, int(round(cx)) - rad)
    y0 = max(0, int(round(cy)) - rad)
    x1 = min(w, int(round(cx)) + rad + 1)
    y1 = min(h, int(round(cy)) + rad + 1)
    roi = use[y0:y1, x0:x1]
    rh, rw = roi.shape[:2]
    if rh < 24 or rw < 24:
        return {"detected": False, "reason": "roi_too_small"}

    blur = cv2.GaussianBlur(roi, (5, 5), 1.2)
    masks = []
    if mode in ("auto", "dark"):
        _, m_dk = cv2.threshold(blur, 0, 255, cv2.THRESH_BINARY_INV | cv2.THRESH_OTSU)
        masks.append(("dark", m_dk))
        bk = max(15, int(round(2.6 * ppm)) | 1)
        m_adk = cv2.adaptiveThreshold(blur, 255, cv2.ADAPTIVE_THRESH_GAUSSIAN_C, cv2.THRESH_BINARY_INV, bk, 7)
        masks.append(("dark_local", m_adk))
    if mode in ("auto", "bright"):
        _, m_br = cv2.threshold(blur, 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)
        masks.append(("bright", m_br))
    if mode in ("auto", "edge"):
        med = float(np.median(blur))
        lo_c = max(12.0, 0.55 * med)
        hi_c = max(36.0, 1.45 * med)
        ed = cv2.Canny(blur, lo_c, hi_c)
        kc = max(3, int(round(0.28 * ppm)) | 1)
        ed = cv2.morphologyEx(ed, cv2.MORPH_CLOSE, cv2.getStructuringElement(cv2.MORPH_RECT, (kc, kc)))
        masks.append(("edge", ed))

    k_open = max(3, int(round(0.14 * ppm)) | 1)
    ker_open = cv2.getStructuringElement(cv2.MORPH_RECT, (k_open, k_open))
    k_rim = max(3, int(round(0.25 * ppm)) | 1)
    ker_rim = cv2.getStructuringElement(cv2.MORPH_RECT, (k_rim, k_rim))

    best = None  # (score, cand_dict)
    for mname, bw in masks:
        if mname in ("dark", "dark_local", "bright"):
            clean = cv2.morphologyEx(bw, cv2.MORPH_CLOSE, ker_open)
            clean = cv2.morphologyEx(clean, cv2.MORPH_OPEN, ker_open)
        else:
            clean = bw
        # RETR_EXTERNAL ensures internal shiny SMD end-caps / markings inside a pocket never hijack the pocket centre!
        cnts, _ = cv2.findContours(clean, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        for c in cnts:
            area = float(cv2.contourArea(c))
            area_mm2 = area / (ppm * ppm)
            if not (0.18 <= area_mm2 <= 95.0):
                continue
            bx, by, bw0, bh0 = cv2.boundingRect(c)
            if bx <= 2 or by <= 2 or (bx + bw0) >= (rw - 2) or (by + bh0) >= (rh - 2):
                continue
            rect = cv2.minAreaRect(c)
            (rcx, rcy), (rw_px, rh_px), ang = rect
            if rw_px < 1.0 or rh_px < 1.0:
                continue
            w_mm, h_mm = rw_px / ppm, rh_px / ppm
            s_min, s_max = min(w_mm, h_mm), max(w_mm, h_mm)
            if s_min < 0.32 or s_max > 12.5 or (s_max / max(1e-3, s_min)) > 5.2:
                continue
            rect_fill = area / max(1.0, rw_px * rh_px)
            if rect_fill < 0.56:
                continue
            per = float(cv2.arcLength(c, True))
            circ = (4.0 * math.pi * area / (per * per)) if per > 0 else 0.0
            M = cv2.moments(c)
            if M["m00"] <= 0:
                continue
            mcx, mcy = M["m10"] / M["m00"], M["m01"] / M["m00"]
            # Blend contour centroid and minAreaRect centre for clean sub-pixel symmetry
            ucx = 0.5 * (mcx + rcx) + x0
            ucy = 0.5 * (mcy + rcy) + y0
            dist_mm = math.hypot(ucx - cx, ucy - cy) / ppm
            if dist_mm > s_mm * 0.92:
                continue
            # Local boundary contrast between pocket interior and immediate rim
            pad_r = k_rim + 2
            px0, py0 = max(0, bx - pad_r), max(0, by - pad_r)
            px1, py1 = min(rw, bx + bw0 + pad_r), min(rh, by + bh0 + pad_r)
            pm = np.zeros((py1 - py0, px1 - px0), dtype=np.uint8)
            cv2.drawContours(pm, [c - np.array([[[px0, py0]]])], -1, 255, -1)
            rim = cv2.subtract(cv2.dilate(pm, ker_rim), pm)
            in_px = roi[py0:py1, px0:px1][pm > 0]
            out_px = roi[py0:py1, px0:px1][rim > 0]
            if in_px.size < 8 or out_px.size < 8:
                continue
            contrast = abs(float(in_px.mean()) - float(out_px.mean()))
            if contrast < 10.0:
                continue
            # Reject / strongly penalise EIA-481 round sprocket holes (~1.5 mm diameter, round, off-centre)
            is_sprocket = (circ >= 0.80 and 1.15 <= s_min <= 1.85 and (s_max / max(1e-3, s_min)) <= 1.22 and dist_mm >= 1.2)
            # Prefer clean rectangular pockets close to crosshair with strong contrast
            mode_w = 0.82 if mname == "edge" else (0.95 if mname == "dark_local" else 1.05)
            shape_w = min(1.0, rect_fill / 0.84) * (0.14 if is_sprocket else 1.0)
            prox_w = math.exp(-dist_mm / 2.8)
            # Mild size bonus for typical SMD pockets/parts (0.6..8 mm) over tiny noise specks
            size_w = 1.0 if s_max >= 0.7 else 0.72
            score = contrast * shape_w * prox_w * mode_w * size_w
            box_raw = cv2.boxPoints(rect)
            box_prev = [[round(float((pt[0] + x0 - cx) / scale), 1), round(float((pt[1] + y0 - cy) / scale), 1)] for pt in box_raw]
            cand = {
                "detected": True,
                "kind": "pocket",
                "dx_px": round(float((ucx - cx) / scale), 2),
                "dy_px": round(float((ucy - cy) / scale), 2),
                "dist_mm": round(float(dist_mm), 3),
                "w_mm": round(float(w_mm), 2),
                "h_mm": round(float(h_mm), 2),
                "angle_deg": round(float(ang), 1),
                "contrast": round(float(contrast), 1),
                "rect_fill": round(float(rect_fill), 3),
                "circularity": round(float(circ), 3),
                "is_sprocket": bool(is_sprocket),
                "mode": mname,
                "score": round(float(score), 2),
                "box_px": box_prev,
                "full_res": bool(raw is not None),
            }
            if best is None or score > best[0]:
                best = (score, cand)

    if best is None:
        return {"detected": False, "reason": "not_found", "full_res": bool(raw is not None)}
    return best[1]


def detect_tip_wide(gray, max_r_frac=0.44):
    """Wide full-frame nozzle tip finder on the bottom camera (1280x1024 raw).
    Covers ~+-14 mm around centre (4x wider than the zoomed 400x320 overlay) so power-on
    home drift is acquired in a single frame without jumping to a neighbour nozzle (22 mm away).
    Returns (dx_raw, dy_raw) in raw frame pixels from frame centre ((w-1)/2, (h-1)/2)."""
    if gray is None or gray.ndim != 2:
        return {"detected": False, "reason": "no_image"}
    h, w = gray.shape[:2]
    if h < 128 or w < 128:
        return {"detected": False, "reason": "image_too_small"}
    cx, cy = 0.5 * (w - 1), 0.5 * (h - 1)
    max_dist = float(min(w, h)) * float(max_r_frac)
    sc = w / 1280.0
    blur = cv2.GaussianBlur(gray, (5, 5), 1.3)
    lo_area, hi_area = 180.0 * sc * sc, 26000.0 * sc * sc
    max_rad = 95.0 * sc

    best = None  # (prio, dist, fx, fy, rad, has_bore)
    for thr_mode in ("otsu", "p92", "p80"):
        if thr_mode == "otsu":
            t_val, bw = cv2.threshold(blur, 0, 255, cv2.THRESH_BINARY | cv2.THRESH_OTSU)
            if t_val < 20:
                continue
        elif thr_mode == "p92":
            t_val = float(np.percentile(blur, 92))
            if t_val < 30:
                continue
            _, bw = cv2.threshold(blur, t_val, 255, cv2.THRESH_BINARY)
        else:
            t_val = float(np.percentile(blur, 80))
            if t_val < 25:
                continue
            _, bw = cv2.threshold(blur, t_val, 255, cv2.THRESH_BINARY)
        cnts, hier = cv2.findContours(bw, cv2.RETR_TREE, cv2.CHAIN_APPROX_SIMPLE)
        if not cnts or hier is None:
            continue
        ha = hier[0]
        for idx, c in enumerate(cnts):
            depth = 0
            par = ha[idx][3]
            while par != -1:
                depth += 1
                par = ha[par][3]
            if (depth % 2) != 0:
                continue
            area = cv2.contourArea(c)
            if not (lo_area <= area <= hi_area):
                continue
            bx0, by0, bw0, bh0 = cv2.boundingRect(c)
            if bx0 <= 3 or by0 <= 3 or (bx0 + bw0) >= (w - 3) or (by0 + bh0) >= (h - 3):
                continue
            per = cv2.arcLength(c, True)
            if per <= 0:
                continue
            circ = 4.0 * math.pi * area / (per * per)
            if circ < 0.62:
                continue
            M = cv2.moments(c)
            if M["m00"] <= 0:
                continue
            fx, fy = M["m10"] / M["m00"], M["m01"] / M["m00"]
            dist = float(math.hypot(fx - cx, fy - cy))
            if dist > max_dist:
                continue
            (_, _), rad = cv2.minEnclosingCircle(c)
            if rad > max_rad or rad < 4.5 * sc:
                continue
            bore = None
            ch = ha[idx][2]
            while ch != -1:
                hc = cnts[ch]
                harea = cv2.contourArea(hc)
                hper = cv2.arcLength(hc, True)
                hcirc = (4.0 * math.pi * harea / (hper * hper)) if hper > 0 else 0.0
                if harea >= 14.0 * sc * sc and hcirc >= 0.55:
                    hM = cv2.moments(hc)
                    if hM["m00"] > 0:
                        hx, hy = hM["m10"] / hM["m00"], hM["m01"] / hM["m00"]
                        if math.hypot(hx - fx, hy - fy) < max(6.0 * sc, 0.45 * rad):
                            bore = (hx, hy, hcirc)
                ch = ha[ch][0]
            if depth >= 2 and bore is not None:
                prio = 0
            elif depth >= 2 or bore is not None:
                prio = 1
            else:
                prio = 2
            use_x, use_y = (bore[0], bore[1]) if (bore is not None and bore[2] >= 0.70) else (fx, fy)
            cand = (prio, dist, use_x, use_y, float(rad), bore is not None)
            if best is None or (cand[0], cand[1]) < (best[0], best[1]):
                best = cand
        if best is not None and best[0] == 0:
            break

    if best is None:
        return {"detected": False, "reason": "not_found", "w": w, "h": h}
    prio, dist, ux, uy, rad, has_bore = best
    return {
        "detected": True,
        "dx_raw": round(float(ux - cx), 2),
        "dy_raw": round(float(uy - cy), 2),
        "dist_px": round(float(dist), 1),
        "radius_px": round(float(rad), 1),
        "prio": int(prio),
        "has_bore": bool(has_bore),
        "w": w, "h": h,
    }


def _render_top_view(src_gray, zoom=1.0, mk=None):
    """Render 960x640 top-camera BGR frame with optional lossless 6MP digital zoom (1x..8x) and scaled overlays."""
    z = max(1.0, min(8.0, float(zoom or 1.0)))
    h, w = src_gray.shape[:2]
    if z > 1.01:
        cw_c = max(120, int(round(w / z)))
        ch_c = max(80, int(round(h / z)))
        x0 = max(0, (w - cw_c) // 2)
        y0 = max(0, (h - ch_c) // 2)
        crop = src_gray[y0:y0 + ch_c, x0:x0 + cw_c]
        view = cv2.resize(crop, (960, 640), interpolation=cv2.INTER_LINEAR)
    elif w != 960 or h != 640:
        view = cv2.resize(src_gray, (960, 640), interpolation=cv2.INTER_LINEAR)
    else:
        view = src_gray
    color_img = cv2.cvtColor(view, cv2.COLOR_GRAY2BGR)
    ch, cw = color_img.shape[:2]
    cx, cy = cw // 2, ch // 2
    if isinstance(mk, dict) and mk.get("detected") and time.time() - mk.get("t", 0.0) < (2.5 if mk.get("kind") in ("pocket", "part_pads") else 1.5):
        mx, my = int(round(cx + mk["dx_px"] * z)), int(round(cy + mk["dy_px"] * z))
        if mk.get("kind") == "pocket":
            col = (255, 255, 0)
            box = mk.get("box_px")
            if isinstance(box, list) and len(box) == 4:
                pts_b = np.array([[int(round(cx + p[0] * z)), int(round(cy + p[1] * z))] for p in box], dtype=np.int32)
                cv2.polylines(color_img, [pts_b], True, col, 2)
            cv2.drawMarker(color_img, (mx, my), (0, 255, 255), cv2.MARKER_CROSS, 20, 2)
            cv2.line(color_img, (cx, cy), (mx, my), (0, 200, 255), 1)
        elif mk.get("kind") == "part_pads":
            pads_p = mk.get("pads_px")
            if isinstance(pads_p, list) and pads_p:
                pad_r_draw = max(3, min(10, int(round(4 * math.sqrt(z))))) if len(pads_p) > 10 else max(6, min(18, int(round(6 * math.sqrt(z)))))
                pts_p = [(int(round(cx + pp[0] * z)), int(round(cy + pp[1] * z))) for pp in pads_p]
                for px_i, py_i in pts_p:
                    cv2.circle(color_img, (px_i, py_i), pad_r_draw, (80, 255, 80), 1 if len(pts_p) > 10 else 2)
                if len(pts_p) == 2:
                    cv2.line(color_img, pts_p[0], pts_p[1], (80, 255, 80), 1)
                elif len(pts_p) == 3:
                    cv2.polylines(color_img, [np.array(pts_p, dtype=np.int32)], True, (80, 255, 80), 1)
            cv2.drawMarker(color_img, (mx, my), (0, 255, 160), cv2.MARKER_CROSS, 24, 2)
            cv2.line(color_img, (cx, cy), (mx, my), (0, 220, 120), 1)
        else:
            col = (255, 220, 0) if mk.get("kind") == "fiducial" else (0, 0, 255)
            cv2.circle(color_img, (mx, my), max(4, int(round(mk.get("r_px", 10) * z))), col, 2)
            cv2.drawMarker(color_img, (mx, my), col, cv2.MARKER_CROSS, 16, 2)

    # Top camera crosshair
    cv2.line(color_img, (cx, 0), (cx, ch), (0, 255, 120), 1)
    cv2.line(color_img, (0, cy), (cw, cy), (0, 255, 120), 1)
    cv2.circle(color_img, (cx, cy), 20, (0, 255, 120), 1)
    cv2.circle(color_img, (cx, cy), 40, (0, 200, 255), 1)
    if z > 1.01:
        tag = f"ZOOM {z:.0f}x (6MP)" if abs(z - round(z)) < 0.05 else f"ZOOM {z:.1f}x (6MP)"
        cv2.rectangle(color_img, (10, 10), (195, 38), (15, 20, 28), -1)
        cv2.rectangle(color_img, (10, 10), (195, 38), (80, 255, 140), 1)
        cv2.putText(color_img, tag, (18, 30), cv2.FONT_HERSHEY_SIMPLEX, 0.58, (80, 255, 140), 2)
    return color_img


def _pkg_pad_footprint(pkg, rot_deg=0.0, axis_shift_deg=0.0, for_closeup=False):
    """Return (kind, offsets_mm) in board coordinates relative to the component centre.
    kind is 'pair' (2 opposing pads straddling a dark gap), 'multi' (3+ pads), or 'center' (cluster fallback).
    for_closeup=True enables dense large-module LGA/thermal arrays (e.g. EC800M) for 6MP single-part alignment
    without affecting low-res whole-board mosaic polishing."""
    s = str(pkg or "").strip().upper()
    if not s:
        return "center", [(0.0, 0.0)]
    a = math.radians(float(rot_deg or 0.0) + float(axis_shift_deg or 0.0))
    ca, sa = math.cos(a), math.sin(a)

    def _rot(dx, dy):
        return (dx * ca - dy * sa, dx * sa + dy * ca)

    # Standard 2-terminal SMD half-pitch (centre-to-pad-centre, mm)
    two_pad = (
        ("0201", 0.35), ("0402", 0.60), ("0603", 0.90), ("0805", 1.08),
        ("1206", 1.55), ("1210", 1.55), ("2010", 2.40), ("2512", 3.00),
        ("SOD-323", 1.05), ("SOD323", 1.05), ("SOD-123", 1.65), ("SOD123", 1.65),
        ("SMA", 2.00), ("SMB", 2.15), ("SMC", 3.30),
        ("IND-5X5", 1.90), ("HDR-1X2", 1.00),
    )
    for key, d in two_pad:
        if key in s:
            return "pair", [_rot(-d, 0.0), _rot(d, 0.0)]
    if "BTN-4MM" in s or ("BTN" in s and "4MM" in s):
        return "multi", [_rot(-2.1, -1.6), _rot(-2.1, 1.6), _rot(2.1, -1.6), _rot(2.1, 1.6)]
    if "UFL" in s or "U.FL" in s or "IPEX" in s:
        # Real Hirose U.FL-R-SMT-1 3-pad RF receptacle (verified from Gerber: 2.95 x 1.52 mm)
        return "multi", [_rot(-1.48, -0.76), _rot(1.48, -0.76), _rot(0.0, 0.76)]
    if "SOT-23-5" in s or "SOT23-5" in s or "TSOT-23-5" in s or "SOT-23-6" in s or "SOT23-6" in s:
        return "multi", [_rot(-0.95, -1.05), _rot(0.0, -1.05), _rot(0.95, -1.05), _rot(-0.95, 1.05), _rot(0.95, 1.05)]
    if "SOT-323" in s or "SOT323" in s or "SC-70" in s or "SC70" in s:
        return "multi", [_rot(-0.65, -0.80), _rot(0.65, -0.80), _rot(0.0, 0.80)]
    if "SOT-89" in s or "SOT89" in s:
        return "multi", [_rot(-1.50, -1.65), _rot(0.0, -1.65), _rot(1.50, -1.65), _rot(0.0, 1.50)]
    if "SOT-223" in s or "SOT223" in s:
        return "multi", [_rot(-2.30, -3.15), _rot(0.0, -3.15), _rot(2.30, -3.15), _rot(0.0, 3.15)]
    if "TO-252" in s or "DPAK" in s:
        return "multi", [_rot(-2.28, -4.40), _rot(2.28, -4.40), _rot(0.0, 1.60)]
    if "SOT-23" in s or "SOT23" in s:
        return "multi", [_rot(-0.95, -1.05), _rot(0.95, -1.05), _rot(0.0, 1.05)]
    if "SOIC" in s or "DDA" in s or "SOP-8" in s or "SOP8" in s:
        pts_m = [_rot(0.0, 0.0)]
        for k in (-1.905, -0.635, 0.635, 1.905):
            pts_m.append(_rot(k, -2.70))
            pts_m.append(_rot(k, 2.70))
        return "multi", pts_m
    if for_closeup and ("EC800" in s or "LTE-" in s):
        # Exact symmetric 52-pad inner thermal/LGA grid of Quectel EC800M-CN (verified from Gerber, centre=(0,0))
        pts_m = []
        for xk in (-0.9, 0.9):
            for yk in (-1.8, 0.0, 1.8):
                pts_m.append(_rot(xk, yk))
        for xk in (-3.2, 3.2):
            for yk in (-4.2, -3.0, -1.8, -0.6, 0.6, 1.8, 3.0, 4.2):
                pts_m.append(_rot(xk, yk))
        for xk in (-5.0, 5.0):
            for yk in (-4.8, -3.6, -2.4, -1.2, 0.0, 1.2, 2.4, 3.6, 4.8):
                pts_m.append(_rot(xk, yk))
        for yk in (-5.95, 5.95):
            for xk in (-3.6, -2.4, -1.2, 1.2, 2.4, 3.6):
                pts_m.append(_rot(xk, yk))
        return "multi", pts_m
    return "center", [(0.0, 0.0)]


def detect_part_pads_6mp(
    gray, raw=None, pkg="C_0402", rot_deg=0.0,
    bx=(0.0, -1.0), by=(-1.0, 0.0),
    cam_xx=-17.5, cam_xy=0.0, cam_yx=0.0, cam_yy=-17.9,
    search_mm=3.5, axis_auto=True,
):
    """Close-up 6MP SMD pad-pair / footprint centre detector for direct board-to-CAD alignment.
    Finds the exact symmetric centre between opposing bright copper pads (with a dark soldermask gap
    at the centre), rejecting LED glare rings and lone vias. Returns preview-pixel offsets (dx_px, dy_px)."""
    src = raw if (raw is not None and raw.ndim == 2 and raw.shape[1] >= 960) else gray
    if src is None or src.ndim != 2 or src.size == 0:
        return {"detected": False, "reason": "no_frame"}
    sh, sw = src.shape[:2]
    scale_raw = float(sw) / 960.0
    cx_src, cy_src = sw * 0.5, sh * 0.5

    ppm_prev = 0.5 * (math.hypot(cam_xx, cam_xy) + math.hypot(cam_yx, cam_yy))
    if not math.isfinite(ppm_prev) or ppm_prev < 2.0 or ppm_prev > 120.0:
        return {"detected": False, "reason": "bad_scale"}
    ppm_raw = ppm_prev * scale_raw
    s_mm = max(1.0, min(6.5, float(search_mm)))

    kind0, offs0 = _pkg_pad_footprint(pkg, rot_deg, 0.0, for_closeup=True)
    is_dense_array = (kind0 == "multi" and len(offs0) >= 12)
    pad_r_mm = max((math.hypot(ox, oy) for ox, oy in offs0), default=0.8)
    if kind0 == "center":
        pad_r_mm = 1.6

    # Crop generous ROI around image centre and work at ~16 px/mm (62 um/px) for fast glare-free top-hat + sub-pixel polish
    half_roi_px = int(round((s_mm + min(pad_r_mm, 10.0) + 2.2) * ppm_raw))
    x0 = max(0, int(round(cx_src)) - half_roi_px)
    y0 = max(0, int(round(cy_src)) - half_roi_px)
    x1 = min(sw, int(round(cx_src)) + half_roi_px)
    y1 = min(sh, int(round(cy_src)) + half_roi_px)
    roi_raw = src[y0:y1, x0:x1]
    if roi_raw.shape[0] < 40 or roi_raw.shape[1] < 40:
        return {"detected": False, "reason": "roi_small"}

    ppm_w = min(ppm_raw, 12.0 if is_dense_array else 16.0)
    ds = ppm_w / ppm_raw
    if ds < 0.99:
        nw_r = max(32, int(round(roi_raw.shape[1] * ds)))
        nh_r = max(32, int(round(roi_raw.shape[0] * ds)))
        roi = cv2.resize(roi_raw, (nw_r, nh_r), interpolation=cv2.INTER_AREA)
    else:
        roi = roi_raw
    rh, rw = roi.shape[:2]
    ds_x = float(rw) / float(roi_raw.shape[1])
    ds_y = float(rh) / float(roi_raw.shape[0])
    rcx = (cx_src - x0 + 0.5) * ds_x - 0.5
    rcy = (cy_src - y0 + 0.5) * ds_y - 0.5
    ppm_w = 0.5 * (ds_x + ds_y) * ppm_raw
    sc_wx = scale_raw * ds_x
    sc_wy = scale_raw * ds_y

    # Glare-proof local top-hat: kernel passes copper pads (0.5..2.5 mm) while completely stripping ~15 mm LED glare rings!
    k_mm = 2.6 if is_dense_array else max(2.2, min(4.8, 2.3 * pad_r_mm))
    k_px = max(5, int(round(k_mm * ppm_w)) | 1)
    th = cv2.morphologyEx(roi, cv2.MORPH_TOPHAT, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k_px, k_px))).astype(np.float32)
    thr = float(np.percentile(th, 82))
    nz = th[th > thr]
    if nz.size < 20:
        return {"detected": False, "reason": "low_contrast"}
    med = float(np.median(nz))
    mad = float(np.median(np.abs(nz - med))) + 1e-3
    E_raw = np.maximum(0.0, (th - thr) / max(8.0, 2.5 * mad))
    E_p = cv2.GaussianBlur(np.tanh(E_raw * 0.85), (0, 0), max(0.8, 0.14 * ppm_w))

    # Map board offsets (ox_b, oy_b) -> working ROI image offsets (du_w, dv_w).
    # Verified sign: a feature at (+dx_m, +dy_m) in machine mm sits at -(J @ [dx_m, dy_m]) in image pixels.
    J00, J01 = cam_xx * sc_wx, cam_yx * sc_wx
    J10, J11 = cam_xy * sc_wy, cam_yy * sc_wy
    bx0, bx1 = float(bx[0]), float(bx[1])
    by0, by1 = float(by[0]), float(by[1])

    def _board_to_img_w(ox_b, oy_b):
        dx_m = ox_b * bx0 + oy_b * by0
        dy_m = ox_b * bx1 + oy_b * by1
        return -(dx_m * J00 + dy_m * J01), -(dx_m * J10 + dy_m * J11)

    def _sample_p(u, v):
        if u < 0.0 or v < 0.0 or u >= rw - 1.0 or v >= rh - 1.0:
            return 0.0
        ui, vi = int(u), int(v)
        du, dv = u - ui, v - vi
        return float(
            E_p[vi, ui] * (1.0 - du) * (1.0 - dv)
            + E_p[vi, ui + 1] * du * (1.0 - dv)
            + E_p[vi + 1, ui] * (1.0 - du) * dv
            + E_p[vi + 1, ui + 1] * du * dv
        )

    # Generic cluster fallback for custom/unknown footprints (finds copper pad group centre near crosshair)
    if kind0 == "center":
        bw_c = (E_raw >= 1.2).astype(np.uint8)
        kern = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (max(3, int(round(0.45 * ppm_w)) | 1),) * 2)
        bw_c = cv2.morphologyEx(bw_c, cv2.MORPH_OPEN, kern)
        nlab, labels, stats, cents_c = cv2.connectedComponentsWithStats(bw_c)
        min_a = max(4, int(round((0.18 * ppm_w) ** 2)))
        max_a = int(round((4.5 * ppm_w) ** 2))
        sel = []
        for lb in range(1, nlab):
            a_px = int(stats[lb, cv2.CC_STAT_AREA])
            if a_px < min_a or a_px > max_a:
                continue
            cu, cv_ = float(cents_c[lb][0]), float(cents_c[lb][1])
            dm = math.hypot(cu - rcx, cv_ - rcy) / ppm_w
            if dm <= s_mm:
                sel.append((cu, cv_, dm, a_px))
        if not sel:
            return {"detected": False, "reason": "not_found", "pkg": str(pkg or "")}
        # Anchor on nearest bright pad cluster and group sibling pads within 3.2 mm
        sel.sort(key=lambda t: t[2])
        au, av = sel[0][0], sel[0][1]
        grp = [t for t in sel if math.hypot(t[0] - au, t[1] - av) / ppm_w <= 3.6]
        uc = 0.5 * (min(t[0] for t in grp) + max(t[0] for t in grp))
        vc = 0.5 * (min(t[1] for t in grp) + max(t[1] for t in grp))
        dist_mm = math.hypot(uc - rcx, vc - rcy) / ppm_w
        if dist_mm > s_mm:
            return {"detected": False, "reason": "not_found", "pkg": str(pkg or "")}
        dx_prev = (uc - rcx) / sc_wx
        dy_prev = (vc - rcy) / sc_wy
        pads_prev = [[round(float((t[0] - rcx) / sc_wx), 1), round(float((t[1] - rcy) / sc_wy), 1)] for t in grp[:12]]
        return {
            "detected": True,
            "kind": "part_pads",
            "dx_px": round(float(dx_prev), 2),
            "dy_px": round(float(dy_prev), 2),
            "dist_mm": round(float(dist_mm), 3),
            "p1_e": 1.0, "p2_e": 1.0, "center_e": 0.0,
            "score": round(float(len(grp)), 3),
            "axis_shift_deg": 0.0,
            "pads_px": pads_prev,
            "pkg": str(pkg or ""),
            "full_res": bool(raw is not None),
        }

    # For asymmetric 3-pin / multi-pad packages (SOT-23, U.FL, SOT-23-5, etc.), search all 4 right-angle rotations!
    # Symmetric dense LGA/BGA arrays (EC800M) only need (0, 90) degrees.
    if axis_auto:
        axis_list = (0.0, 90.0) if (kind0 == "pair" or is_dense_array) else (0.0, 90.0, 180.0, 270.0)
    else:
        axis_list = (0.0,)
    best = None

    for ax_sh in axis_list:
        kind, offs = _pkg_pad_footprint(pkg, rot_deg, ax_sh, for_closeup=True)
        pads_w = [_board_to_img_w(ox, oy) for ox, oy in offs]
        max_r_w = max((math.hypot(u, v) for u, v in pads_w), default=8.0)
        pad_disk_r = max(2, int(round((0.40 if is_dense_array else max(0.22, min(0.65, 0.38 * min(pad_r_mm, 2.2)))) * ppm_w)))
        half_t = int(math.ceil(max_r_w)) + pad_disk_r + 3
        tsize = 2 * half_t + 1
        if tsize >= min(rh, rw) - 4:
            continue

        T = np.zeros((tsize, tsize), dtype=np.float32)
        for pu, pv in pads_w:
            cv2.circle(T, (int(round(half_t + pu)), int(round(half_t + pv))), pad_disk_r, 1.0, -1)
        if kind == "pair":
            gap_r = max(2, int(round(max(0.18, min(0.55, 0.34 * pad_r_mm)) * ppm_w)))
            cv2.circle(T, (half_t, half_t), gap_r, -0.75, -1)
        elif not any(math.hypot(pu, pv) < 0.35 * ppm_w for pu, pv in pads_w):
            # Multi-pad packages without a centre thermal pad have dark soldermask at the centre
            gap_r = max(2, int(round(max(0.20, min(0.55, 0.28 * min(pad_r_mm, 2.5))) * ppm_w)))
            cv2.circle(T, (half_t, half_t), gap_r, -0.55, -1)
        T = cv2.GaussianBlur(T, (0, 0), max(0.8, 0.14 * ppm_w))
        tnorm = float(np.sqrt(np.sum(T * T))) + 1e-6
        rmap = cv2.matchTemplate(E_p, T, cv2.TM_CCORR) / tnorm
        mh_r, mw_r = rmap.shape[:2]

        # Extract top 10 well-separated peaks inside search_mm
        work = rmap.copy()
        sup_r = max(4, int(round(max(0.55, 0.75 * min(pad_r_mm, 2.5)) * ppm_w)))
        peaks = []
        for _ in range(10):
            _, pv_max, _, ploc = cv2.minMaxLoc(work)
            if pv_max <= 0.05:
                break
            lx, ly = int(ploc[0]), int(ploc[1])
            work[max(0, ly - sup_r):min(mh_r, ly + sup_r + 1), max(0, lx - sup_r):min(mw_r, lx + sup_r + 1)] = -1e9
            uc, vc = float(lx + half_t), float(ly + half_t)
            dist_mm = math.hypot(uc - rcx, vc - rcy) / ppm_w
            if dist_mm <= s_mm:
                peaks.append((uc, vc, dist_mm))

        has_ctr_pad = any(math.hypot(pu, pv) < 0.35 * ppm_w for pu, pv in pads_w)

        def _eval_center(uc, vc):
            if kind == "pair":
                e1 = _sample_p(uc + pads_w[0][0], vc + pads_w[0][1])
                e2 = _sample_p(uc + pads_w[1][0], vc + pads_w[1][1])
                ec = _sample_p(uc, vc)
                # Require BOTH pads bright, reasonably balanced, and centre darker than pads
                if e1 < 0.22 or e2 < 0.22:
                    return None
                if min(e1, e2) < 0.35 * max(e1, e2):
                    return None
                if ec > 0.80 * min(e1, e2):
                    return None
                raw_sc = math.sqrt(e1 * e2) + 0.25 * (e1 + e2) - 0.50 * ec
                return raw_sc, e1, e2, ec
            else:
                vals = [_sample_p(uc + pu, vc + pv) for pu, pv in pads_w]
                ec = _sample_p(uc, vc)
                if len(vals) == 3:
                    # 3-pin package (SOT-23, U.FL, SOT-323, TO-252): require ALL 3 pads clearly bright and balanced!
                    if min(vals) < 0.18 or max(vals) < 0.26:
                        return None
                    if min(vals) < 0.25 * max(vals):
                        return None
                    mean_v = sum(vals) / 3.0
                    if not has_ctr_pad and ec > 0.85 * mean_v:
                        return None
                    geo = (vals[0] * vals[1] * vals[2]) ** (1.0 / 3.0)
                    raw_sc = geo + 0.30 * mean_v - (0.35 * ec if not has_ctr_pad else 0.0)
                    return raw_sc, min(vals), max(vals), ec
                hits_m = sum(1 for v in vals if v >= 0.20)
                min_hits = max(6, int(math.ceil(0.45 * len(vals)))) if is_dense_array else max(2, int(math.ceil(0.60 * len(vals))))
                if hits_m < min_hits:
                    return None
                mean_v = sum(vals) / max(1, len(vals))
                raw_sc = mean_v - (0.25 * ec if (not has_ctr_pad and not is_dense_array) else 0.0)
                return raw_sc, min(vals), max(vals), ec

        # Gentle preference for standard rot+0 deg over rotated orientations when scores tie
        ax_pref = 1.0 if abs(ax_sh) < 1e-3 else 0.90
        for uc0, vc0, d0 in peaks:
            ev0 = _eval_center(uc0, vc0)
            if ev0 is None:
                continue
            # Continuous sub-pixel polish directly on E_p (<0.05 px = <3 um)
            uc, vc = uc0, vc0
            best_raw = ev0[0]
            for stp in (0.6, 0.2, 0.06):
                for _ in range(5):
                    imp = False
                    for du, dv in ((-stp, 0.0), (stp, 0.0), (0.0, -stp), (0.0, stp)):
                        ev = _eval_center(uc + du, vc + dv)
                        if ev is not None and ev[0] > best_raw + 1e-5:
                            best_raw = ev[0]
                            uc, vc = uc + du, vc + dv
                            imp = True
                    if not imp:
                        break
            ev_f = _eval_center(uc, vc)
            if ev_f is None:
                continue
            # Unclipped connected-component pad-blob centroid refinement for BOTH 2-pad and 3+/multi-pad packages (<20 um!)
            rad_mm = 0.65 if is_dense_array else max(0.55, min(3.8, (2.1 if pad_r_mm >= 1.6 else 1.45) * min(pad_r_mm, 2.2)))
            rad_c = max(4, int(round(rad_mm * ppm_w)))
            sr = max(2, int(round((0.35 if is_dense_array else max(0.24, 0.34 * min(pad_r_mm, 2.0))) * ppm_w)))
            shifts_u, shifts_v = [], []
            for pu, pv in pads_w:
                cx0 = int(round(uc + pu))
                cy0 = int(round(vc + pv))
                xa, xb = max(0, cx0 - rad_c), min(rw, cx0 + rad_c + 1)
                ya, yb = max(0, cy0 - rad_c), min(rh, cy0 + rad_c + 1)
                patch = E_raw[ya:yb, xa:xb]
                if patch.size == 0:
                    continue
                sxa, sxb = max(0, (cx0 - xa) - sr), min(patch.shape[1], (cx0 - xa) + sr + 1)
                sya, syb = max(0, (cy0 - ya) - sr), min(patch.shape[0], (cy0 - ya) + sr + 1)
                sub_p = patch[sya:syb, sxa:sxb]
                if sub_p.size == 0:
                    continue
                pmax = float(sub_p.max())
                if pmax <= 0.15:
                    continue
                py_loc, px_loc = np.unravel_index(int(np.argmax(sub_p)), sub_p.shape)
                seed_x, seed_y = sxa + int(px_loc), sya + int(py_loc)
                bw = (patch >= 0.48 * pmax).astype(np.uint8)
                nlab, labels = cv2.connectedComponents(bw)
                lbl = int(labels[seed_y, seed_x])
                if lbl <= 0:
                    continue
                mask_c = (labels == lbl)
                w_p = patch[mask_c]
                ys_c, xs_c = np.nonzero(mask_c)
                wsum = float(w_p.sum())
                if wsum <= 1e-6:
                    continue
                bc_u = float(xa + (xs_c * w_p).sum() / wsum)
                bc_v = float(ya + (ys_c * w_p).sum() / wsum)
                shifts_u.append(bc_u - (uc + pu))
                shifts_v.append(bc_v - (vc + pv))
            if kind == "pair" and len(shifts_u) == 2:
                du_ref = 0.5 * (shifts_u[0] + shifts_u[1])
                dv_ref = 0.5 * (shifts_v[0] + shifts_v[1])
                if math.hypot(du_ref, dv_ref) <= max(0.55, 1.55 * pad_r_mm) * ppm_w:
                    uc += du_ref
                    vc += dv_ref
            elif kind == "multi" and len(shifts_u) >= (max(6, int(math.ceil(0.45 * len(pads_w)))) if is_dense_array else max(2, int(math.ceil(0.60 * len(pads_w))))):
                du_ref = float(np.median(shifts_u))
                dv_ref = float(np.median(shifts_v))
                if math.hypot(du_ref, dv_ref) <= max(0.55, 1.2 * min(pad_r_mm, 2.2)) * ppm_w:
                    uc += du_ref
                    vc += dv_ref
            dist_mm = math.hypot(uc - rcx, vc - rcy) / ppm_w
            if dist_mm > s_mm:
                continue
            # Proximity prior prevents jumping to an adjacent identical resistor 4 mm away
            rank = ev_f[0] * math.exp(-dist_mm / 4.2) * ax_pref
            if best is None or rank > best[0]:
                dx_prev = (uc - rcx) / sc_wx
                dy_prev = (vc - rcy) / sc_wy
                pads_prev = [[round(float(dx_prev + pu / sc_wx), 1), round(float(dy_prev + pv / sc_wy), 1)] for pu, pv in pads_w[:32]]
                best = (rank, {
                    "detected": True,
                    "kind": "part_pads",
                    "dx_px": round(float(dx_prev), 2),
                    "dy_px": round(float(dy_prev), 2),
                    "dist_mm": round(float(dist_mm), 3),
                    "p1_e": round(float(ev_f[1]), 3),
                    "p2_e": round(float(ev_f[2]), 3),
                    "center_e": round(float(ev_f[3]), 3),
                    "score": round(float(ev_f[0]), 3),
                    "axis_shift_deg": float(ax_sh),
                    "pads_px": pads_prev,
                    "pkg": str(pkg or ""),
                    "full_res": bool(raw is not None),
                })

    if best is None:
        return {"detected": False, "reason": "not_found", "pkg": str(pkg or "")}
    return best[1]


def _match_csv_to_mosaic(canvas, xmin, ymin, ppm, parts=None, sol=None, nom_pts=None, max_tilt_deg=15.0):
    """Match CSV component coordinates against the stitched top-camera mosaic with continuous board tilt (+-max_tilt_deg).
    Two modes:
      - Full mode (parts=[{x,y,s}]): searches all 8 D4 orientations x continuous tilt, detects 1x2 / 2x1 panels along
        the tilted axis, returns clean orthogonal board_origin + live rigid tilt transform (nx,ny,px,py,cos,sin,theta_deg)
        and flags wrong CSV files.
      - Locked per-board mode (nom_pts=[{x,y,s}] in nominalMachine mm across all placed copies): searches continuous tilt
        [-max_tilt_deg, +max_tilt_deg] (plus 180-deg reversed check) in ~0.15 s and returns the exact rigid shift+tilt
        for THIS incoming board without altering board_origin or panel."""
    if canvas is None or canvas.ndim != 2 or canvas.size == 0:
        return {"ok": False, "matched": False, "reason": "no_scan", "error": "هنوز اسکن برد انجام نشده است."}
    locked_mode = isinstance(nom_pts, list) and len(nom_pts) > 0
    raw_in = nom_pts if locked_mode else (parts or [])
    pts = [(float(p["x"]), float(p["y"]), float(p.get("s", 1.0))) for p in raw_in]
    if len(pts) < 4:
        return {"ok": False, "matched": False, "reason": "too_few_parts", "error": "حداقل ۴ قطعه برای تطبیق خودکار لازم است."}
    max_tilt = max(1.0, min(25.0, float(max_tilt_deg)))

    mh, mw = canvas.shape[:2]
    valid = canvas > 0
    if int(valid.sum()) < 400:
        return {"ok": False, "matched": False, "reason": "empty_scan", "error": "تصویر اسکن برد خالی است."}

    # Restrict ROI to scanned fiducial rectangle (+34 mm margin so inner marks or +-15 deg tilt never clip corners).
    roi_x0, roi_y0, roi_x1, roi_y1 = 0, 0, mw, mh
    fid_w, fid_h = None, None
    tilt_prior = None
    if isinstance(sol, dict) and isinstance(sol.get("marks"), list) and len(sol["marks"]) >= 2:
        ms = [m for m in sol["marks"] if isinstance(m, dict) and "x_mm" in m and "y_mm" in m]
        if len(ms) >= 2:
            mxs = [float(m["x_mm"]) for m in ms]
            mys = [float(m["y_mm"]) for m in ms]
            fw, fh = max(mxs) - min(mxs), max(mys) - min(mys)
            if fw >= 10.0 and fh >= 10.0:
                fid_w, fid_h = fw, fh
                margin = 34.0
                roi_x0 = max(0, int(math.floor((min(mxs) - margin - xmin) * ppm)))
                roi_y0 = max(0, int(math.floor((min(mys) - margin - ymin) * ppm)))
                roi_x1 = min(mw, int(math.ceil((max(mxs) + margin - xmin) * ppm)))
                roi_y1 = min(mh, int(math.ceil((max(mys) + margin - ymin) * ppm)))
            dxm = float(ms[1]["x_mm"]) - float(ms[0]["x_mm"])
            dym = float(ms[1]["y_mm"]) - float(ms[0]["y_mm"])
            if math.hypot(dxm, dym) >= 10.0:
                ang0 = ((math.degrees(math.atan2(dym, dxm)) + 45.0) % 90.0) - 45.0
                if abs(ang0) <= max_tilt:
                    tilt_prior = ang0

    sub = canvas[roi_y0:roi_y1, roi_x0:roi_x1]
    sub_v = valid[roi_y0:roi_y1, roi_x0:roi_x1]
    sh, sw = sub.shape[:2]
    roi_w_mm, roi_h_mm = sw / ppm, sh / ppm
    roi_x0_mm = xmin + roi_x0 / ppm
    roi_y0_mm = ymin + roi_y0 / ppm

    k_th = max(5, int(round(ppm * 2.8)) | 1)
    tophat = cv2.morphologyEx(sub, cv2.MORPH_TOPHAT, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (k_th, k_th))).astype(np.float32)
    gx = cv2.Sobel(sub, cv2.CV_32F, 1, 0, ksize=3)
    gy = cv2.Sobel(sub, cv2.CV_32F, 0, 1, ksize=3)
    edge = cv2.magnitude(gx, gy)
    if int(sub_v.sum()) < 200:
        return {"ok": False, "matched": False, "reason": "empty_roi"}
    t_v = tophat[sub_v]
    e_v = edge[sub_v]
    t_med = float(np.median(t_v))
    t_mad = float(np.median(np.abs(t_v - t_med))) * 1.4826
    e_med = float(np.median(e_v))
    e_mad = float(np.median(np.abs(e_v - e_med))) * 1.4826
    t_clean = np.maximum(0.0, tophat - (t_med + 2.5 * t_mad))
    e_clean = np.maximum(0.0, edge - (e_med + 2.5 * e_mad))
    p98_t = max(25.0, float(np.percentile(t_clean[sub_v], 98)))
    p98_e = max(35.0, float(np.percentile(e_clean[sub_v], 98)))
    raw_e = np.clip(0.65 * (t_clean / p98_t) + 0.35 * (e_clean / p98_e), 0.0, 2.0)
    sig_e = max(0.8, 0.40 * ppm)
    smooth_e = cv2.GaussianBlur(raw_e, (0, 0), sig_e)
    mu = float(smooth_e[sub_v].mean())
    sd = max(1e-4, float(smooth_e[sub_v].std()))
    E = np.zeros_like(smooth_e, dtype=np.float32)
    E[sub_v] = np.clip((smooth_e[sub_v] - mu) / sd, -2.5, 6.0)
    hit_thr = max(0.30, float(np.percentile(raw_e[sub_v], 90)) + 0.12)

    # Half-resolution energy map for fast coarse continuous-angle search
    if ppm > 2.2 and sw >= 80 and sh >= 80:
        ppm_c = ppm * 0.5
        E_c = cv2.resize(E, (max(16, sw // 2), max(16, sh // 2)), interpolation=cv2.INTER_AREA)
    else:
        ppm_c = ppm
        E_c = E

    # Crisp small-kernel top-hat energy map E_fp that preserves the dark soldermask valley between 2-pad chips
    # (prevents 1-point centroid templates from sliding +1.1..1.3 mm onto one copper pad!).
    ks_fp = max(3, int(round(ppm * 1.4)) | 1)
    th_fp = cv2.morphologyEx(sub, cv2.MORPH_TOPHAT, cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (ks_fp, ks_fp))).astype(np.float32)
    th_fp_v = th_fp[sub_v]
    thr_fp = float(np.percentile(th_fp_v, 85))
    nz_fp = th_fp_v[th_fp_v > thr_fp]
    med_fp = float(np.median(nz_fp)) if nz_fp.size else 1.0
    mad_fp = float(np.median(np.abs(nz_fp - med_fp))) + 1e-3 if nz_fp.size else 1.0
    raw_fp = np.zeros_like(th_fp, dtype=np.float32)
    raw_fp[sub_v] = np.maximum(0.0, (th_fp[sub_v] - thr_fp) / max(6.0, 2.5 * mad_fp))
    E_fp = cv2.GaussianBlur(np.tanh(raw_fp * 0.85), (0, 0), max(0.55, 0.20 * ppm))

    def _sample_fp(u, v):
        u0 = np.floor(u).astype(np.int32)
        v0 = np.floor(v).astype(np.int32)
        ok = (u0 >= 0) & (v0 >= 0) & (u0 < sw - 1) & (v0 < sh - 1)
        out = np.zeros_like(u, dtype=np.float32)
        if not np.any(ok):
            return out
        ui, vi = u0[ok], v0[ok]
        du = (u[ok] - ui).astype(np.float32)
        dv = (v[ok] - vi).astype(np.float32)
        out[ok] = (
            E_fp[vi, ui] * (1.0 - du) * (1.0 - dv)
            + E_fp[vi, ui + 1] * du * (1.0 - dv)
            + E_fp[vi + 1, ui] * (1.0 - du) * dv
            + E_fp[vi + 1, ui + 1] * du * dv
        )
        return out

    def _polish_footprints(build_rel_fn, px0, py0, th0, axis_candidates=(0.0, 90.0)):
        """Escape 1-pad local optima and lock dead-centre between opposing copper pads using
        symmetric pair energy sqrt(E(p1)*E(p2)) + 0.25*(E(p1)+E(p2)) - 0.35*E(center)."""
        best_overall = None
        for ax_sh in axis_candidates:
            data_fp = build_rel_fn(ax_sh)
            if data_fp is None:
                continue
            p1x, p1y, p2x, p2y, pcx, pcy, mxa, mya, mwa, n_total = data_fp
            has_pairs = p1x.size > 0
            if not has_pairs and mxa.size == 0:
                continue

            def _fp_score(px, py, deg):
                rad = math.radians(deg)
                cs, sn = math.cos(rad), math.sin(rad)
                sc = 0.0
                if has_pairs:
                    e1 = _sample_fp((px + cs * p1x - sn * p1y - roi_x0_mm) * ppm, (py + sn * p1x + cs * p1y - roi_y0_mm) * ppm)
                    e2 = _sample_fp((px + cs * p2x - sn * p2y - roi_x0_mm) * ppm, (py + sn * p2x + cs * p2y - roi_y0_mm) * ppm)
                    ec = _sample_fp((px + cs * pcx - sn * pcy - roi_x0_mm) * ppm, (py + sn * pcx + cs * pcy - roi_y0_mm) * ppm)
                    sc += float(np.sum(np.sqrt(np.maximum(0.0, e1 * e2)) + 0.25 * (e1 + e2) - 0.35 * ec))
                if mxa.size > 0:
                    em = _sample_fp((px + cs * mxa - sn * mya - roi_x0_mm) * ppm, (py + sn * mxa + cs * mya - roi_y0_mm) * ppm)
                    sc += float(np.sum(em * mwa))
                return sc

            # Local grid +-2.4 mm x +-1.2 deg around Stage-1 peak to jump straight from a single pad into the symmetric centre!
            best_s = -1e9
            best_p = (px0, py0, th0)
            for dth in (-1.2, -0.6, 0.0, 0.6, 1.2):
                th_try = max(-max_tilt, min(max_tilt, th0 + dth))
                rad = math.radians(th_try)
                cs, sn = math.cos(rad), math.sin(rad)
                if has_pairs:
                    r1x = cs * p1x - sn * p1y
                    r1y = sn * p1x + cs * p1y
                    r2x = cs * p2x - sn * p2y
                    r2y = sn * p2x + cs * p2y
                    rcx = cs * pcx - sn * pcy
                    rcy = sn * pcx + cs * pcy
                if mxa.size > 0:
                    rmx = cs * mxa - sn * mya
                    rmy = sn * mxa + cs * mya
                for dx in (-2.4, -2.1, -1.8, -1.5, -1.2, -0.9, -0.6, -0.3, 0.0, 0.3, 0.6, 0.9, 1.2, 1.5, 1.8, 2.1, 2.4):
                    qx = px0 + dx - roi_x0_mm
                    for dy in (-2.4, -2.1, -1.8, -1.5, -1.2, -0.9, -0.6, -0.3, 0.0, 0.3, 0.6, 0.9, 1.2, 1.5, 1.8, 2.1, 2.4):
                        qy = py0 + dy - roi_y0_mm
                        sc = 0.0
                        if has_pairs:
                            e1 = _sample_fp((qx + r1x) * ppm, (qy + r1y) * ppm)
                            e2 = _sample_fp((qx + r2x) * ppm, (qy + r2y) * ppm)
                            ec = _sample_fp((qx + rcx) * ppm, (qy + rcy) * ppm)
                            sc += float(np.sum(np.sqrt(np.maximum(0.0, e1 * e2)) + 0.25 * (e1 + e2) - 0.35 * ec))
                        if mxa.size > 0:
                            em = _sample_fp((qx + rmx) * ppm, (qy + rmy) * ppm)
                            sc += float(np.sum(em * mwa))
                        if sc > best_s:
                            best_s = sc
                            best_p = (px0 + dx, py0 + dy, th_try)
            px_f, py_f, th_f = best_p
            for sxy, sa in ((0.25, 0.25), (0.08, 0.08), (0.025, 0.025), (0.01, 0.01)):
                for _ in range(5):
                    improved = False
                    for dth in (-sa, sa):
                        nt = max(-max_tilt, min(max_tilt, th_f + dth))
                        sc = _fp_score(px_f, py_f, nt)
                        if sc > best_s + 1e-6:
                            best_s, th_f, improved = sc, nt, True
                    for ddx, ddy in ((-sxy, 0.0), (sxy, 0.0), (0.0, -sxy), (0.0, sxy)):
                        sc = _fp_score(px_f + ddx, py_f + ddy, th_f)
                        if sc > best_s + 1e-6:
                            best_s, px_f, py_f, improved = sc, px_f + ddx, py_f + ddy, True
                    if not improved:
                        break
            # Compute pad-based hit count at polished pose
            rad = math.radians(th_f)
            cs, sn = math.cos(rad), math.sin(rad)
            fp_hits = 0
            if has_pairs:
                e1 = _sample_fp((px_f + cs * p1x - sn * p1y - roi_x0_mm) * ppm, (py_f + sn * p1x + cs * p1y - roi_y0_mm) * ppm)
                e2 = _sample_fp((px_f + cs * p2x - sn * p2y - roi_x0_mm) * ppm, (py_f + sn * p2x + cs * p2y - roi_y0_mm) * ppm)
                fp_hits += int(np.sum(((e1 >= 0.16) & (e2 >= 0.16)) | ((np.maximum(e1, e2) >= 0.32) & (np.minimum(e1, e2) >= 0.08))))
            cand = {
                "score": best_s, "px": px_f, "py": py_f, "theta": th_f,
                "cs": cs, "sn": sn, "axis_shift": ax_sh,
                "pair_hits": fp_hits, "pair_total": int(p1x.size), "n_total": int(n_total),
            }
            if best_overall is None or cand["score"] > best_overall["score"]:
                best_overall = cand
        return best_overall

    def _pack_fp_arrays(items_spec):
        p1x, p1y, p2x, p2y, pcx, pcy = [], [], [], [], [], []
        mx_l, my_l, mw_l = [], [], []
        for kind, cx, cy, pads in items_spec:
            if kind == "pair" and len(pads) == 2:
                p1x.append(pads[0][0]); p1y.append(pads[0][1])
                p2x.append(pads[1][0]); p2y.append(pads[1][1])
                pcx.append(cx); pcy.append(cy)
            elif kind == "multi" and pads:
                w = 1.0 / len(pads)
                for ox, oy in pads:
                    mx_l.append(ox); my_l.append(oy); mw_l.append(w)
            else:
                mx_l.append(cx); my_l.append(cy); mw_l.append(0.35)
        if len(p1x) < 3:
            return None
        return (
            np.array(p1x, dtype=np.float64), np.array(p1y, dtype=np.float64),
            np.array(p2x, dtype=np.float64), np.array(p2y, dtype=np.float64),
            np.array(pcx, dtype=np.float64), np.array(pcy, dtype=np.float64),
            np.array(mx_l, dtype=np.float64), np.array(my_l, dtype=np.float64),
            np.array(mw_l, dtype=np.float64), len(items_spec),
        )

    bxs = [p[0] for p in pts]
    bys = [p[1] for p in pts]
    csv_w, csv_h = max(bxs) - min(bxs), max(bys) - min(bys)

    def _rot_flip(u, v, rot, sx, sy):
        if rot == 90:
            rx, ry = -v, u
        elif rot == 180:
            rx, ry = -u, -v
        elif rot == 270:
            rx, ry = v, -u
        else:
            rx, ry = u, v
        return sx * rx, sy * ry

    def _inv_rot_flip(dx, dy, rot, sx, sy):
        rx, ry = sx * dx, sy * dy
        if rot == 90:
            return ry, -rx
        if rot == 180:
            return -rx, -ry
        if rot == 270:
            return -ry, rx
        return rx, ry

    def _eval_angle(E_map, map_ppm, rel_pts, theta_deg, sig_t_mm, want_hits=False, want_res=False, center_hint=None, hint_margin_mm=8.0):
        mh_m, mw_m = E_map.shape[:2]
        rad = math.radians(theta_deg)
        cs, sn = math.cos(rad), math.sin(rad)
        rpts = [(cs * dx - sn * dy, sn * dx + cs * dy, wt) for dx, dy, wt in rel_pts]
        rx0 = min(p[0] for p in rpts)
        rx1 = max(p[0] for p in rpts)
        ry0 = min(p[1] for p in rpts)
        ry1 = max(p[1] for p in rpts)
        pad_px = max(3, int(round(1.5 * map_ppm)))
        tw = int(math.ceil((rx1 - rx0) * map_ppm)) + 2 * pad_px + 2
        th = int(math.ceil((ry1 - ry0) * map_ppm)) + 2 * pad_px + 2
        if tw >= mw_m - 2 or th >= mh_m - 2 or tw < 5 or th < 5:
            return None
        T = np.zeros((th, tw), dtype=np.float32)
        # Bilinear sub-pixel splatting so T(theta) is smooth down to <0.02 deg with zero pixel stair-stepping
        for rx, ry, wt in rpts:
            w_cl = min(2.0, max(0.6, wt))
            fx = (rx - rx0) * map_ppm + pad_px
            fy = (ry - ry0) * map_ppm + pad_px
            ix, iy = int(math.floor(fx)), int(math.floor(fy))
            ax, ay = fx - ix, fy - iy
            if 0 <= ix < tw - 1 and 0 <= iy < th - 1:
                T[iy, ix] += w_cl * (1.0 - ax) * (1.0 - ay)
                T[iy, ix + 1] += w_cl * ax * (1.0 - ay)
                T[iy + 1, ix] += w_cl * (1.0 - ax) * ay
                T[iy + 1, ix + 1] += w_cl * ax * ay
        sig_t = max(0.85, sig_t_mm * map_ppm)
        T = cv2.GaussianBlur(T, (0, 0), sig_t)
        tnorm = float(np.sqrt(np.sum(T * T))) + 1e-6
        off_x = off_y = 0
        if center_hint is not None and not want_res:
            hx, hy = center_hint
            est_lx = int(round((hx + rx0 - roi_x0_mm) * map_ppm - pad_px))
            est_ly = int(round((hy + ry0 - roi_y0_mm) * map_ppm - pad_px))
            mpx = max(6, int(round(hint_margin_mm * map_ppm)))
            sx0 = max(0, est_lx - mpx)
            sy0 = max(0, est_ly - mpx)
            sx1 = min(mw_m, est_lx + tw + mpx)
            sy1 = min(mh_m, est_ly + th + mpx)
            if (sx1 - sx0) > tw + 2 and (sy1 - sy0) > th + 2:
                E_use = E_map[sy0:sy1, sx0:sx1]
                off_x, off_y = sx0, sy0
            else:
                E_use = E_map
        else:
            E_use = E_map
        res = cv2.matchTemplate(E_use, T, cv2.TM_CCORR) / tnorm
        _, max_v, _, max_loc = cv2.minMaxLoc(res)
        lx, ly = int(max_loc[0]), int(max_loc[1])
        dlx = dly = 0.0
        rh, rw = res.shape[:2]
        if 0 < lx < rw - 1:
            a, b, c_ = float(res[ly, lx - 1]), float(res[ly, lx]), float(res[ly, lx + 1])
            den = (a - 2.0 * b + c_)
            if abs(den) > 1e-6:
                dlx = max(-0.5, min(0.5, 0.5 * (a - c_) / den))
        if 0 < ly < rh - 1:
            a, b, c_ = float(res[ly - 1, lx]), float(res[ly, lx]), float(res[ly + 1, lx])
            den = (a - 2.0 * b + c_)
            if abs(den) > 1e-6:
                dly = max(-0.5, min(0.5, 0.5 * (a - c_) / den))
        med = float(np.median(res))
        r_std = max(1e-4, float(np.std(res)))
        z_sc = (float(max_v) - med) / r_std
        glx = off_x + lx + dlx
        gly = off_y + ly + dly
        px = roi_x0_mm + (glx + pad_px) / map_ppm - rx0
        py = roi_y0_mm + (gly + pad_px) / map_ppm - ry0
        out = {
            "theta": float(theta_deg), "cs": cs, "sn": sn,
            "px": px, "py": py, "score": float(max_v), "z": float(z_sc),
            "lx": glx, "ly": gly, "tw": tw, "th": th, "pad_px": pad_px,
            "med": med, "r_std": r_std,
        }
        if want_hits:
            rad_px = max(2, int(round(0.95 * ppm)))
            hits = 0
            in_cnt = 0
            for rx, ry, _ in rpts:
                ux = int(round((px + rx - xmin) * ppm)) - roi_x0
                uy = int(round((py + ry - ymin) * ppm)) - roi_y0
                if 0 <= ux < sw and 0 <= uy < sh and sub_v[uy, ux]:
                    in_cnt += 1
                    patch = raw_e[max(0, uy - rad_px):min(sh, uy + rad_px + 1), max(0, ux - rad_px):min(sw, ux + rad_px + 1)]
                    if float(patch.max()) >= hit_thr:
                        hits += 1
            out["hits"] = hits
            out["total"] = len(rel_pts)
            out["in_cnt"] = in_cnt
            out["hit_frac"] = hits / max(1, len(rel_pts))
        if want_res:
            out["res"] = res
        return out

    def _score_continuous(rel_arr, px, py, theta_deg):
        rad = math.radians(theta_deg)
        cs, sn = math.cos(rad), math.sin(rad)
        ux = (px + cs * rel_arr[:, 0] - sn * rel_arr[:, 1] - roi_x0_mm) * ppm
        uy = (py + sn * rel_arr[:, 0] + cs * rel_arr[:, 1] - roi_y0_mm) * ppm
        ix = np.floor(ux).astype(np.int32)
        iy = np.floor(uy).astype(np.int32)
        ok = (ix >= 0) & (ix < sw - 1) & (iy >= 0) & (iy < sh - 1)
        if not np.any(ok):
            return -1e9
        ix, iy = ix[ok], iy[ok]
        ax = (ux[ok] - ix).astype(np.float32)
        ay = (uy[ok] - iy).astype(np.float32)
        v = (smooth_e[iy, ix] * (1.0 - ax) * (1.0 - ay) +
             smooth_e[iy, ix + 1] * ax * (1.0 - ay) +
             smooth_e[iy + 1, ix] * (1.0 - ax) * ay +
             smooth_e[iy + 1, ix + 1] * ax * ay)
        # Smooth strictly-concave glare-robust saturation on smooth_e (peaks remain sharp, glare rings saturate smoothly)
        return float(np.sum(rel_arr[ok, 2] * np.tanh(v * 0.85)))

    def _refine_theta(rel_pts, coarse_ev):
        coarse_th = coarse_ev["theta"]
        hint = (coarse_ev["px"], coarse_ev["py"])
        # Fine sweep +-2.0 deg (step 0.40 deg) inside a tight local window around coarse peak
        lo1, hi1 = max(-max_tilt, coarse_th - 2.0), min(max_tilt, coarse_th + 2.0)
        n1 = max(3, int(round((hi1 - lo1) / 0.40)) + 1)
        best1 = None
        for th in np.linspace(lo1, hi1, n1):
            ev = _eval_angle(E, ppm, rel_pts, float(th), 0.48, center_hint=hint, hint_margin_mm=7.5)
            if ev is not None and (best1 is None or ev["score"] > best1["score"]):
                best1 = ev
        if best1 is None:
            return None
        # Continuous glare-robust coordinate-search polish in (px, py, theta) directly on E (<2 ms, <0.02 deg)
        rel_arr = np.array(rel_pts, dtype=np.float64)
        px_f, py_f, th_f = float(best1["px"]), float(best1["py"]), float(best1["theta"])
        best_s = _score_continuous(rel_arr, px_f, py_f, th_f)
        for step_xy, step_th in ((0.25, 0.25), (0.10, 0.10), (0.04, 0.04), (0.015, 0.015)):
            for _ in range(4):
                improved = False
                for dth in (-step_th, step_th):
                    nt = max(-max_tilt, min(max_tilt, th_f + dth))
                    s = _score_continuous(rel_arr, px_f, py_f, nt)
                    if s > best_s + 1e-6:
                        best_s, th_f, improved = s, nt, True
                for dx, dy in ((-step_xy, 0.0), (step_xy, 0.0), (0.0, -step_xy), (0.0, step_xy)):
                    s = _score_continuous(rel_arr, px_f + dx, py_f + dy, th_f)
                    if s > best_s + 1e-6:
                        best_s, px_f, py_f, improved = s, px_f + dx, py_f + dy, True
                if not improved:
                    break
        ev_out = _eval_angle(E, ppm, rel_pts, th_f, 0.45, want_hits=True, want_res=True)
        if ev_out is not None and math.hypot(px_f - ev_out["px"], py_f - ev_out["py"]) <= 1.2:
            dpx, dpy = px_f - ev_out["px"], py_f - ev_out["py"]
            ev_out["px"] = px_f
            ev_out["py"] = py_f
            ev_out["lx"] += dpx * ppm
            ev_out["ly"] += dpy * ppm
        return ev_out

    # --- Mode A: Locked per-board continuous tilt alignment (nom_pts already in nominalMachine mm) ---
    if locked_mode:
        mu_nx = sum(p[0] for p in pts) / len(pts)
        mu_ny = sum(p[1] for p in pts) / len(pts)
        rel = [(p[0] - mu_nx, p[1] - mu_ny, p[2]) for p in pts]
        step_c = 1.5
        c_angles = list(np.arange(-max_tilt, max_tilt + 0.01, step_c))
        if 0.0 not in c_angles:
            c_angles.append(0.0)
        if tilt_prior is not None:
            c_angles.append(tilt_prior)
        best_c = None
        for th in c_angles:
            ev = _eval_angle(E_c, ppm_c, rel, float(th), 0.85)
            if ev is not None and (best_c is None or ev["z"] > best_c["z"]):
                best_c = ev
        if best_c is None:
            return {
                "ok": True, "matched": False, "reason": "csv_larger_than_scan",
                "csv_size_mm": [round(csv_w, 1), round(csv_h, 1)],
                "scan_size_mm": [round(fid_w or roi_w_mm, 1), round(fid_h or roi_h_mm, 1)],
                "error": f"ابعاد برد ({csv_w:.1f}×{csv_h:.1f} mm) از محدودهٔ اسکن‌شده ({roi_w_mm:.1f}×{roi_h_mm:.1f} mm) بزرگ‌تر است.",
            }
        best = _refine_theta(rel, best_c)
        if best is None:
            return {"ok": True, "matched": False, "reason": "weak_correlation"}
        # If nom_pts carry package+rotation+board-axis vectors, polish dead-centre between opposing copper pads!
        pad_axis_used = None
        def _build_locked_fp(ax_sh):
            spec = []
            for p_raw in raw_in:
                pkg = p_raw.get("pkg") or ""
                bx_v = p_raw.get("bx")
                by_v = p_raw.get("by")
                cx = float(p_raw["x"]) - mu_nx
                cy = float(p_raw["y"]) - mu_ny
                if pkg and isinstance(bx_v, (list, tuple)) and len(bx_v) == 2 and isinstance(by_v, (list, tuple)) and len(by_v) == 2:
                    kind, offs = _pkg_pad_footprint(pkg, float(p_raw.get("rot", 0.0)), ax_sh)
                    pads = [(cx + ox * float(bx_v[0]) + oy * float(by_v[0]), cy + ox * float(bx_v[1]) + oy * float(by_v[1])) for ox, oy in offs]
                    spec.append((kind, cx, cy, pads))
                else:
                    spec.append(("center", cx, cy, [(cx, cy)]))
            return _pack_fp_arrays(spec)

        fp_res = _polish_footprints(_build_locked_fp, best["px"], best["py"], best["theta"], axis_candidates=(0.0, 90.0))
        fp_pair_frac_a = 0.0
        if fp_res is not None and fp_res["pair_total"] >= 3 and fp_res["pair_hits"] >= max(2, int(0.35 * fp_res["pair_total"])):
            best["px"] = fp_res["px"]
            best["py"] = fp_res["py"]
            best["theta"] = fp_res["theta"]
            best["cs"] = fp_res["cs"]
            best["sn"] = fp_res["sn"]
            pad_axis_used = fp_res["axis_shift"]
            fp_pair_frac_a = fp_res["pair_hits"] / max(1, fp_res["pair_total"])
            # Re-evaluate hits counting symmetric pair hits
            non_pair_hits = max(0, best["hits"] - fp_res["pair_total"])
            best["hits"] = min(best["total"], max(best["hits"], fp_res["pair_hits"] + non_pair_hits))
            best["hit_frac"] = best["hits"] / max(1, best["total"])
        # Also check 180-deg reversed board on the rail so we catch backwards boards loudly
        rev_best = None
        for dth in (-4.0, -2.0, 0.0, 2.0, 4.0):
            evr = _eval_angle(E_c, ppm_c, rel, 180.0 + dth, 0.85)
            if evr is not None and (rev_best is None or evr["z"] > rev_best["z"]):
                rev_best = evr
        z_rev = rev_best["z"] if rev_best is not None else 0.0
        margin = best["z"] / max(1e-4, z_rev) if z_rev > 0 else 2.0
        flipped_180 = (z_rev >= 6.5 and z_rev > best["z"] * 1.18)
        z_ok_a = (best["z"] >= 6.5) or (fp_pair_frac_a >= 0.70 and best["z"] >= 5.5 and margin >= 1.25)
        matched = (not flipped_180) and (best["hit_frac"] >= 0.45) and z_ok_a and (margin >= 1.15 or best["z"] >= 11.0)
        conf = "high" if (matched and ((best["z"] >= 8.0 and best["hit_frac"] >= 0.65 and margin >= 1.20) or (fp_pair_frac_a >= 0.75 and best["z"] >= 6.0 and margin >= 1.25))) else ("medium" if matched else "low")
        why = "flipped_180" if flipped_180 else (None if matched else ("low_pad_overlap" if best["hit_frac"] < 0.45 else ("weak_correlation" if not z_ok_a else "ambiguous_orientation")))
        shift = math.hypot(best["px"] - mu_nx, best["py"] - mu_ny)
        return {
            "ok": True,
            "matched": bool(matched),
            "confidence": conf,
            "reason": why,
            "tilt_deg": round(best["theta"], 3),
            "shift_mm": round(shift, 3),
            "rigid": {
                "nx": round(mu_nx, 4), "ny": round(mu_ny, 4),
                "px": round(best["px"], 4), "py": round(best["py"], 4),
                "cos": round(best["cs"], 8), "sin": round(best["sn"], 8),
                "theta_deg": round(best["theta"], 4),
                "shift": round(shift, 4),
            },
            "z_score": round(best["z"], 2),
            "pad_hit_frac": round(best["hit_frac"], 3),
            "hits": int(best["hits"]),
            "total": int(best["total"]),
            "margin_ratio": round(margin, 2),
            "csv_size_mm": [round(csv_w, 1), round(csv_h, 1)],
            "scan_size_mm": [round(fid_w or roi_w_mm, 1), round(fid_h or roi_h_mm, 1)],
        }

    # --- Mode B: Full 8-orientation x continuous-tilt CSV auto-match + panel pitch discovery ---
    # When a clean 4-fiducial rectangle (rect4) already measured the board's physical tilt angle,
    # constrain the coarse search around tilt_prior +- 3.5 deg (faster AND prevents false +-9 deg cross-panel jumps!).
    has_rect4_prior = isinstance(sol, dict) and sol.get("kind") == "rect4" and tilt_prior is not None
    if has_rect4_prior:
        lo_t = max(-max_tilt, float(tilt_prior) - 3.5)
        hi_t = min(max_tilt, float(tilt_prior) + 3.5)
        c_angles = list(np.arange(lo_t, hi_t + 0.01, 1.0))
        c_angles.append(float(tilt_prior))
    else:
        c_angles = list(np.arange(-max_tilt, max_tilt + 0.01, 2.0))
        if 0.0 not in c_angles:
            c_angles.append(0.0)
        if tilt_prior is not None:
            c_angles.append(tilt_prior)

    coarse_by_orient = []
    for rot in (0, 90, 180, 270):
        for sx, sy in ((1, 1), (1, -1)):
            qpts = [(_rot_flip(x, y, rot, sx, sy), s) for x, y, s in pts]
            mu_qx = sum(q[0][0] for q in qpts) / len(qpts)
            mu_qy = sum(q[0][1] for q in qpts) / len(qpts)
            rel = [(q[0][0] - mu_qx, q[0][1] - mu_qy, q[1]) for q in qpts]
            best_c = None
            for th in c_angles:
                ev = _eval_angle(E_c, ppm_c, rel, float(th), 0.80)
                if ev is not None and (best_c is None or ev["z"] > best_c["z"]):
                    best_c = ev
            if best_c is not None:
                coarse_by_orient.append({
                    "rot": rot, "sx": sx, "sy": sy,
                    "mu_qx": mu_qx, "mu_qy": mu_qy, "rel": rel,
                    "coarse": best_c,
                })

    if not coarse_by_orient:
        return {
            "ok": True, "matched": False, "reason": "csv_larger_than_scan",
            "csv_size_mm": [round(csv_w, 1), round(csv_h, 1)],
            "scan_size_mm": [round(fid_w or roi_w_mm, 1), round(fid_h or roi_h_mm, 1)],
            "error": f"ابعاد فایل CSV ({csv_w:.1f}×{csv_h:.1f} mm) از محدودهٔ اسکن‌شده ({roi_w_mm:.1f}×{roi_h_mm:.1f} mm) بزرگ‌تر است.",
        }

    coarse_by_orient.sort(key=lambda o: o["coarse"]["z"], reverse=True)
    orient_results = []
    for cand_o in coarse_by_orient[:3]:
        ev_fin = _refine_theta(cand_o["rel"], cand_o["coarse"])
        if ev_fin is None:
            continue
        ev_fin.update({"rot": cand_o["rot"], "sx": cand_o["sx"], "sy": cand_o["sy"], "mu_qx": cand_o["mu_qx"], "mu_qy": cand_o["mu_qy"]})
        orient_results.append(ev_fin)
    if not orient_results:
        return {"ok": True, "matched": False, "reason": "csv_larger_than_scan"}

    orient_results.sort(key=lambda r: (r["z"] * (0.5 + 0.5 * r["hit_frac"])), reverse=True)
    best = orient_results[0]
    sec = orient_results[1] if len(orient_results) > 1 else None
    margin = best["z"] / max(1e-4, sec["z"]) if sec else 2.0

    # Secondary peak panel detection (e.g. 1x2 / 2x1 2-up panel), un-rotating (dmx, dmy) by -theta into orthogonal CAD pitch!
    panel = {"cols": 1, "rows": 1, "pitch_x": 0.0, "pitch_y": 0.0, "detected_copies": 1}
    if best["z"] >= 4.5 and "res" in best:
        rmap = best["res"].copy()
        rh, rw = rmap.shape[:2]
        sup_x = max(8, int(round(0.60 * (best["tw"] - 2 * best["pad_px"]))))
        sup_y = max(8, int(round(0.60 * (best["th"] - 2 * best["pad_px"]))))
        ilx, ily = int(round(best["lx"])), int(round(best["ly"]))
        rmap[max(0, ily - sup_y):min(rh, ily + sup_y + 1), max(0, ilx - sup_x):min(rw, ilx + sup_x + 1)] = -1e9
        _, v2, _, loc2 = cv2.minMaxLoc(rmap)
        z2 = (float(v2) - best["med"]) / best["r_std"]
        if v2 >= 0.55 * best["score"] and z2 >= 4.0:
            l2x, l2y = int(loc2[0]), int(loc2[1])
            d2x = d2y = 0.0
            if 0 < l2x < rw - 1 and rmap[l2y, l2x - 1] > -1e8 and rmap[l2y, l2x + 1] > -1e8:
                a, b, c_ = float(rmap[l2y, l2x - 1]), float(rmap[l2y, l2x]), float(rmap[l2y, l2x + 1])
                den = (a - 2.0 * b + c_)
                if abs(den) > 1e-6:
                    d2x = max(-0.5, min(0.5, 0.5 * (a - c_) / den))
            if 0 < l2y < rh - 1 and rmap[l2y - 1, l2x] > -1e8 and rmap[l2y + 1, l2x] > -1e8:
                a, b, c_ = float(rmap[l2y - 1, l2x]), float(rmap[l2y, l2x]), float(rmap[l2y + 1, l2x])
                den = (a - 2.0 * b + c_)
                if abs(den) > 1e-6:
                    d2y = max(-0.5, min(0.5, 0.5 * (a - c_) / den))
            dmx = (l2x + d2x - best["lx"]) / ppm
            dmy = (l2y + d2y - best["ly"]) / ppm
            if (dmx + 0.25 * dmy) < 0:
                best["px"] += dmx
                best["py"] += dmy
                dmx, dmy = -dmx, -dmy
            # Un-rotate panel shift by R(-theta) before mapping to orthogonal CAD pitch
            ux = best["cs"] * dmx + best["sn"] * dmy
            uy = -best["sn"] * dmx + best["cs"] * dmy
            px_cad, py_cad = _inv_rot_flip(ux, uy, best["rot"], best["sx"], best["sy"])
            if abs(py_cad) >= abs(px_cad):
                panel = {"cols": 1, "rows": 2, "pitch_x": round(px_cad, 2), "pitch_y": round(py_cad, 2), "detected_copies": 2}
            else:
                panel = {"cols": 2, "rows": 1, "pitch_x": round(px_cad, 2), "pitch_y": round(py_cad, 2), "detected_copies": 2}

    # Joint 2-pad / multi-pad footprint polish across ALL detected copies (escapes 1-pad +-1.3 mm bias and locks tilt to ~0.04 deg!).
    pad_axis_used = None
    copies_cad = [(0.0, 0.0)]
    if panel["detected_copies"] >= 2 and (abs(panel["pitch_x"]) > 1.0 or abs(panel["pitch_y"]) > 1.0):
        # On a physical panelized PCB, copies are orthogonal along the panel axis; zero any tiny residual
        # cross-axis component absorbed from a rough Stage-1 tilt so joint 2-copy polish recovers the true tilt!
        cpx_0, cpy_0 = float(panel["pitch_x"]), float(panel["pitch_y"])
        if abs(cpy_0) >= 15.0 and abs(cpx_0) <= 2.5:
            cpx_0 = 0.0
        elif abs(cpx_0) >= 15.0 and abs(cpy_0) <= 2.5:
            cpy_0 = 0.0
        copies_cad.append((cpx_0, cpy_0))

    def _build_full_fp(ax_sh):
        spec = []
        rot_b, sx_b, sy_b = best["rot"], best["sx"], best["sy"]
        mu_qx_b, mu_qy_b = best["mu_qx"], best["mu_qy"]
        for cpx, cpy in copies_cad:
            for p_raw in raw_in:
                bx, by = float(p_raw["x"]) + cpx, float(p_raw["y"]) + cpy
                pkg = p_raw.get("pkg") or ""
                r_deg = float(p_raw.get("rot", 0.0))
                qx0, qy0 = _rot_flip(bx, by, rot_b, sx_b, sy_b)
                cx, cy = qx0 - mu_qx_b, qy0 - mu_qy_b
                kind, offs = _pkg_pad_footprint(pkg, r_deg, ax_sh)
                if kind in ("pair", "multi"):
                    pads = []
                    for ox_b, oy_b in offs:
                        pqx, pqy = _rot_flip(bx + ox_b, by + oy_b, rot_b, sx_b, sy_b)
                        pads.append((pqx - mu_qx_b, pqy - mu_qy_b))
                    spec.append((kind, cx, cy, pads))
                else:
                    spec.append(("center", cx, cy, [(cx, cy)]))
        return _pack_fp_arrays(spec)

    fp_res = _polish_footprints(_build_full_fp, best["px"], best["py"], best["theta"], axis_candidates=(0.0, 90.0))
    fp_pair_frac = 0.0
    if fp_res is not None and fp_res["pair_total"] >= 3 and fp_res["pair_hits"] >= max(2, int(0.35 * fp_res["pair_total"])):
        best["px"] = fp_res["px"]
        best["py"] = fp_res["py"]
        best["theta"] = fp_res["theta"]
        best["cs"] = fp_res["cs"]
        best["sn"] = fp_res["sn"]
        pad_axis_used = fp_res["axis_shift"]
        fp_pair_frac = fp_res["pair_hits"] / max(1, fp_res["pair_total"])
        # Recompute orthogonal CAD pitch using the polished tilt angle if 2 copies were detected
        if panel["detected_copies"] >= 2 and "dmx" in locals() and "dmy" in locals():
            ux2 = best["cs"] * dmx + best["sn"] * dmy
            uy2 = -best["sn"] * dmx + best["cs"] * dmy
            px2, py2 = _inv_rot_flip(ux2, uy2, best["rot"], best["sx"], best["sy"])
            panel["pitch_x"] = round(px2, 2)
            panel["pitch_y"] = round(py2, 2)
        pair_per_copy = max(1, fp_res["pair_total"] // len(copies_cad))
        pair_hits_avg = int(round(fp_res["pair_hits"] / len(copies_cad)))
        non_pair = max(0, best["total"] - pair_per_copy)
        best["hits"] = min(best["total"], max(best["hits"], pair_hits_avg + min(non_pair, best["hits"])))
        best["hit_frac"] = best["hits"] / max(1, best["total"])

    ox = best["px"] - best["mu_qx"]
    oy = best["py"] - best["mu_qy"]
    size_bad = False
    if fid_w is not None and fid_h is not None:
        if min(csv_w, csv_h) > max(fid_w, fid_h) + 25.0 or max(csv_w, csv_h) > max(fid_w, fid_h) + 32.0:
            size_bad = True
    orient_ok = (margin >= 1.18) or (best["z"] >= 11.0)
    # 2-pad bare PCBs have dark soldermask at component centres (lowering Stage-1 single-dot z slightly);
    # when symmetric 2-pad footprint verification independently confirms >=70% dual-pad hits with clean margin, allow z >= 5.5.
    z_ok = (best["z"] >= 6.5) or (fp_pair_frac >= 0.70 and best["z"] >= 5.5 and margin >= 1.25)
    matched = (not size_bad) and (best["hit_frac"] >= 0.45) and z_ok and orient_ok
    conf = "high" if (matched and ((best["z"] >= 8.5 and best["hit_frac"] >= 0.65 and margin >= 1.22) or (fp_pair_frac >= 0.75 and best["z"] >= 6.0 and margin >= 1.30))) else ("medium" if (matched and margin >= 1.18) else "low")
    why = None
    if size_bad:
        why = "size_mismatch"
    elif best["hit_frac"] < 0.45:
        why = "low_pad_overlap"
    elif not z_ok:
        why = "weak_correlation"
    elif not orient_ok:
        why = "ambiguous_orientation"

    return {
        "ok": True,
        "matched": bool(matched),
        "confidence": conf,
        "reason": why,
        "board_origin": {"x": round(ox, 3), "y": round(oy, 3)},
        "board_rot": int(best["rot"]),
        "flip_x": bool(best["sx"] == -1),
        "flip_y": bool(best["sy"] == -1),
        "tilt_deg": round(best["theta"], 3),
        "rigid": {
            "nx": round(best["px"], 4), "ny": round(best["py"], 4),
            "px": round(best["px"], 4), "py": round(best["py"], 4),
            "cos": round(best["cs"], 8), "sin": round(best["sn"], 8),
            "theta_deg": round(best["theta"], 4),
            "shift": 0.0,
        },
        "panel": panel,
        "z_score": round(best["z"], 2),
        "pad_hit_frac": round(best["hit_frac"], 3),
        "hits": int(best["hits"]),
        "total": int(best["total"]),
        "margin_ratio": round(margin, 2),
        "csv_size_mm": [round(csv_w, 1), round(csv_h, 1)],
        "scan_size_mm": [round(fid_w or roi_w_mm, 1), round(fid_h or roi_h_mm, 1)],
    }


def _v2_board_scan_match_csv(qs, data):
    raw_nom = data.get("nom_pts")
    raw_parts = data.get("parts")
    use_nom = isinstance(raw_nom, list) and len(raw_nom) > 0
    src_list = raw_nom if use_nom else raw_parts
    if not isinstance(src_list, list) or not src_list or len(src_list) > 3000:
        raise _V2Refusal(400, "bad_request", param="nom_pts" if use_nom else "parts", value=None)
    clean = []
    for item in src_list:
        if not isinstance(item, dict):
            raise _V2Refusal(400, "bad_request", param="nom_pts" if use_nom else "parts", value=None)
        x, y = item.get("x"), item.get("y")
        if not (isinstance(x, (int, float)) and isinstance(y, (int, float)) and math.isfinite(x) and math.isfinite(y)):
            continue
        entry = {"x": float(x), "y": float(y), "s": float(item.get("s", 1.0)) if isinstance(item.get("s", 1.0), (int, float)) else 1.0}
        if isinstance(item.get("pkg"), str) and item["pkg"].strip():
            entry["pkg"] = item["pkg"].strip()
        if isinstance(item.get("rot"), (int, float)) and math.isfinite(item["rot"]):
            entry["rot"] = float(item["rot"])
        if isinstance(item.get("bx"), list) and len(item["bx"]) == 2 and all(isinstance(v, (int, float)) and math.isfinite(v) for v in item["bx"]):
            entry["bx"] = [float(item["bx"][0]), float(item["bx"][1])]
        if isinstance(item.get("by"), list) and len(item["by"]) == 2 and all(isinstance(v, (int, float)) and math.isfinite(v) for v in item["by"]):
            entry["by"] = [float(item["by"][0]), float(item["by"][1])]
        clean.append(entry)
    max_tilt = data.get("max_tilt_deg", 15.0)
    if not isinstance(max_tilt, (int, float)) or not math.isfinite(max_tilt):
        max_tilt = 15.0
    with lock:
        canvas = board_scan["canvas"].copy() if board_scan["canvas"] is not None else None
        xmin, ymin, ppm = float(board_scan["x_min"]), float(board_scan["y_min"]), float(board_scan["ppm"])
        sol = dict(board_scan["result"]) if isinstance(board_scan.get("result"), dict) else None
    if use_nom:
        res = _match_csv_to_mosaic(canvas, xmin, ymin, ppm, parts=None, sol=sol, nom_pts=clean, max_tilt_deg=float(max_tilt))
    else:
        res = _match_csv_to_mosaic(canvas, xmin, ymin, ppm, parts=clean, sol=sol, nom_pts=None, max_tilt_deg=float(max_tilt))
    return 200, res


_V2_GET = {
    "/api/v2/health": _v2_health,
    "/api/v2/dots": _v2_dots,
    "/api/v2/tip": _v2_tip,
    "/api/v2/cal/active": _v2_cal_active,
    "/api/v2/cal/history": _v2_cal_history,
    "/api/v2/aoi/job": _v2_aoi_job,
    "/api/v2/aoi/jobs": _v2_aoi_jobs,
}
# path -> handler(qs, body_dict)
_V2_POST = {
    "/api/v2/session/begin": _v2_session_begin,
    "/api/v2/cal/activate": _v2_cal_activate,
    "/api/v2/aoi/capture": _v2_aoi_capture,
    "/api/v2/aoi/capture-fov": _v2_aoi_capture_fov,
    "/api/v2/aoi/inspect": _v2_aoi_inspect,
    "/api/v2/aoi/board": _v2_aoi_board,
    "/api/v2/board-scan/match-csv": _v2_board_scan_match_csv,
}
# /api/v2/session/<id>/<action> -> handler(id, qs, body_dict); GET /api/v2/cal/record/<id> and
# GET /api/v2/session/<id> -> handler(id, qs)
_V2_SESSION_POST = {"sample": _v2_session_sample, "finish": _v2_session_finish, "cancel": _v2_session_cancel}
_V2_SESSION_PATH = re.compile(r"^/api/v2/session/([A-Za-z0-9_-]{1,64})/(sample|finish|cancel)\Z")
_V2_SESSION_GET_PATH = re.compile(r"^/api/v2/session/([A-Za-z0-9_-]{1,64})\Z")    # GET: still live?
_V2_RECORD_PATH = re.compile(r"^/api/v2/cal/record/([^/]{1,128})\Z")


def v2_dispatch(method, path, qs, headers, body):
    """One /api/v2 request -> (HTTP status, JSON-able dict).

    Opens no socket and needs no handler: StreamHandler calls it with what it read off the
    wire, and scripts/test_camera_v2.py calls it directly. Never raises - an unexpected error is
    a 500 internal_error answer, so a bad request cannot kill the handler thread silently."""
    try:
        if method == "POST":
            refused = _origin_refusal(headers)
            if refused:
                return refused
        if vcore is None:
            return 503, {"ok": False, "reason": "vision_unavailable", "detail": {"error": VCORE_ERROR}}
        if vsess is None and path.startswith(("/api/v2/session/", "/api/v2/cal/")):
            return 503, {"ok": False, "reason": "vision_unavailable", "detail": {"error": VSESS_ERROR}}
        if aoi is None and path.startswith("/api/v2/aoi/"):
            return 503, {"ok": False, "reason": "vision_unavailable", "detail": {"error": AOI_ERROR}}
        if method == "GET":
            route = _V2_GET.get(path)
            if route is not None:
                return route(qs)
            m = _V2_RECORD_PATH.match(path)
            if m:
                return _v2_cal_record(m.group(1), qs)
            m = _V2_SESSION_GET_PATH.match(path)
            if m:
                return _v2_session_get(m.group(1), qs)
            return 404, {"ok": False, "reason": "not_found", "detail": {"path": path}}
        if method == "POST":
            try:
                data = json.loads(body.decode("utf-8")) if body else {}
            except Exception:
                data = None
            if not isinstance(data, dict):
                return 400, {"ok": False, "reason": "bad_json", "detail": {}}
            route = _V2_POST.get(path)
            if route is not None:
                return route(qs, data)
            m = _V2_SESSION_PATH.match(path)
            if m:
                return _V2_SESSION_POST[m.group(2)](m.group(1), qs, data)
            return 404, {"ok": False, "reason": "not_found", "detail": {"path": path}}
        return 405, {"ok": False, "reason": "method_not_allowed", "detail": {"method": method}}
    except _V2Refusal as r:
        return r.status, r.body
    except Exception as e:
        if vsess is not None and isinstance(e, vsess.Refusal):
            # vision_session's refusals (a plan outside the soft limits, a session kind not yet
            # available, a record that cannot be activated...): its reason ids, its detail.
            return e.status, e.body()
        return 500, {"ok": False, "reason": "internal_error", "detail": {"error": f"{type(e).__name__}: {e}"}}


def nozzle_center_payload():
    """/api/vision/nozzle-center: the live tip offset, now with how old it is and whether the
    camera is online. The offset is recomputed on every bottom frame; when frames stop arriving
    it keeps its last value, and only age_ms shows that. (Honesty only: its scale is still the
    unverified MICRONS_PER_PIXEL, and its consumers are unchanged.)"""
    with lock:
        off = dict(camera_state["bottom"]["offset"])
        t = camera_state["bottom"].get("offset_t")
        online = camera_state["bottom"]["online"]
    off["age_ms"] = _age_ms(t)
    off["online"] = online
    return off


class StreamHandler(BaseHTTPRequestHandler):
    def end_headers(self):
        self.send_header('Access-Control-Allow-Origin', '*')
        super().end_headers()

    def do_OPTIONS(self):
        self.send_response(200)
        # The console page (localhost:8080) POSTs JSON to /api/v2: cross-origin with a body,
        # which the browser preflights and will not send unless these two allow it.
        self.send_header('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
        self.send_header('Access-Control-Allow-Headers', 'Content-Type')
        self.end_headers()

    def _send_v2(self, status, obj):
        try:
            data = vcore.canonical_json(obj) if vcore is not None else json.dumps(obj).encode('utf-8')
        except Exception as e:
            status = 500
            data = json.dumps({"ok": False, "reason": "internal_error",
                               "detail": {"error": f"{type(e).__name__}: {e}"}}).encode('utf-8')
        self.send_response(status)
        self.send_header('Content-Type', 'application/json; charset=utf-8')
        self.send_header('Cache-Control', 'no-store')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        url = urlparse(self.path)
        if not url.path.startswith("/api/v2/"):
            # Only /api/v2 takes a POST; anywhere else, the answer this server gave before it
            # had a do_POST at all.
            self.send_error(501, "Unsupported method ('POST')")
            return
        refused = _origin_refusal(self.headers)
        if refused:
            self._send_v2(*refused)
            return
        try:
            length = int(self.headers.get('Content-Length') or 0)
        except ValueError:
            length = -1
        if length < 0 or length > V2_MAX_BODY:
            self._send_v2(413 if length > V2_MAX_BODY else 400,
                          {"ok": False, "reason": "bad_request",
                           "detail": {"content_length": self.headers.get('Content-Length'), "max": V2_MAX_BODY}})
            return
        body = self.rfile.read(length) if length else b""
        self._send_v2(*v2_dispatch("POST", url.path, parse_qs(url.query), self.headers, body))

    def do_GET(self):
        url = urlparse(self.path)
        path = url.path
        qs = parse_qs(url.query)

        # 0. /api/v2: measurements on fresh raw frames (see v2_dispatch).
        if path.startswith("/api/v2/"):
            self._send_v2(*v2_dispatch("GET", path, qs, self.headers, b""))
            return

        # 1. API: Camera LED Controls
        if path == "/api/camera/light":
            target = qs.get("cam", ["both"])[0].lower()
            state = int(qs.get("state", [1])[0]) == 1
            set_camera_light(target, state)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({"success": True, "target": target, "state": state}).encode('utf-8'))
            return

        # 2. API: Status & Health
        if path in ("/status", "/health"):
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            with lock:
                st = {
                    "top": {
                        "online": camera_state["top"]["online"], 
                        "fps": camera_state["top"]["fps"], 
                        "light": camera_state["top"]["light"], 
                        "model": camera_state["top"]["model"]
                    },
                    "bottom": {
                        "online": camera_state["bottom"]["online"], 
                        "fps": camera_state["bottom"]["fps"], 
                        "light": camera_state["bottom"]["light"], 
                        "model": camera_state["bottom"]["model"],
                        "offset": camera_state["bottom"]["offset"]
                    }
                }
            self.wfile.write(json.dumps(st).encode('utf-8'))
            return

        # 3. API: Live Nozzle Centering Values
        if path == "/api/vision/nozzle-center":
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(nozzle_center_payload()).encode('utf-8'))
            return

        # Camera image settings: /api/camera/settings?cam=bottom&exposure=200&gain=0&contrast=2.5&brightness=-40
        # Any parameter left out is unchanged; "auto" for exposure/gain hands control back.
        if path == "/api/camera/settings":
            key = "top" if qs.get("cam", ["bottom"])[0] == "top" else "bottom"
            st = cam_settings[key]
            for name in ("exposure", "gain"):
                if name in qs:
                    v = qs[name][0]
                    st[name] = None if v == "auto" else float(v)
                    st["dirty"] = True
            if "contrast" in qs:
                st["contrast"] = max(0.2, min(6.0, float(qs["contrast"][0])))
            if "brightness" in qs:
                st["brightness"] = max(-200, min(200, int(float(qs["brightness"][0]))))
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({k: v for k, v in st.items()}).encode('utf-8'))
            return

        # Bottom camera: the nozzle tip seen from below, nearest the image centre (640x512 px).
        if path == "/api/vision/bottom-mark":
            with lock:
                gray = camera_state["bottom"].get("gray")
                online = camera_state["bottom"]["online"]
            res = {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "online": online}
            if gray is not None:
                res.update(detect_round_mark(gray))
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        if path == "/api/vision/find-tip-wide":
            with lock:
                prev_gray = camera_state["bottom"].get("gray")
                if prev_gray is not None:
                    prev_gray = prev_gray.copy()
                online = bool(camera_state["bottom"]["online"])
            raw = None
            if online:
                try:
                    got = frame_slots["bottom"].fresh(n=1, skip=0, timeout=0.35)
                    if got and got[0][1] is not None:
                        raw = got[0][1]
                except Exception:
                    raw = None
            if raw is not None:
                use_img = cv2.cvtColor(raw, cv2.COLOR_BGR2GRAY) if raw.ndim == 3 else raw
                res = detect_tip_wide(use_img)
                res["full_res"] = True
            elif prev_gray is not None:
                up = cv2.resize(prev_gray, (prev_gray.shape[1] * 2, prev_gray.shape[0] * 2), interpolation=cv2.INTER_LINEAR)
                res = detect_tip_wide(up)
                res["full_res"] = False
            else:
                res = {"detected": False, "reason": "camera_offline"}
            res["ok"] = True
            res["online"] = online
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Bottom camera: live single-frame part angle, centre offset & correction (full-res raw frame when available).
        if path == "/api/vision/bottom-part":
            pkg = qs.get("pkg", ["auto"])[0]
            try:
                target_deg = float(qs.get("target_deg", [0.0])[0])
                k_r = float(qs.get("k_r", [17.778])[0])
                xx = float(qs.get("xx", [16.0])[0])
                xy = float(qs.get("xy", [0.0])[0])
                yx = float(qs.get("yx", [0.0])[0])
                yy = float(qs.get("yy", [-16.0])[0])
                roi_px = float(qs["roi_px"][0]) if "roi_px" in qs else None
            except Exception as ex:
                self.send_response(400)
                self.send_header('Content-Type', 'application/json')
                self.end_headers()
                self.wfile.write(json.dumps({"detected": False, "reason": "bad_params", "error": str(ex)}).encode('utf-8'))
                return
            with lock:
                prev_gray = camera_state["bottom"].get("gray")
                if prev_gray is not None:
                    prev_gray = prev_gray.copy()
                online = bool(camera_state["bottom"]["online"])
            raw = None
            if online:
                try:
                    got = frame_slots["bottom"].fresh(n=1, skip=0, timeout=0.4)
                    if got and got[0][1] is not None:
                        raw = got[0][1]
                except Exception:
                    raw = None
            use_img = raw if raw is not None else prev_gray
            if use_img is None:
                res = {"detected": False, "online": online, "reason": "camera_offline", "pkg": pkg}
            else:
                if use_img.ndim == 3:
                    use_img = cv2.cvtColor(use_img, cv2.COLOR_BGR2GRAY)
                pw = prev_gray.shape[1] if prev_gray is not None else 640
                sc = float(use_img.shape[1]) / max(1.0, float(pw))
                # J maps machine (dx_mm, dy_mm) -> image (du_px, dv_px)
                J = np.array([[xx * sc, yx * sc], [xy * sc, yy * sc]], dtype=np.float64)
                res, jpg = detect_bottom_part_angle(
                    use_img, J, pkg=pkg,
                    roi_px=(roi_px * sc if roi_px is not None else None),
                    target_deg=target_deg, k_r=k_r, render=True,
                )
                res["online"] = online
                res["full_res"] = (raw is not None)
                with lock:
                    bottom_part_last.update({"jpg": jpg, "t": time.time(), "res": dict(res)})
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        if path == "/api/vision/bottom-part/image":
            with lock:
                jpg = bottom_part_last.get("jpg")
            if jpg is None:
                self.send_response(404)
                self.end_headers()
                return
            self.send_response(200)
            self.send_header('Content-Type', 'image/jpeg')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(jpg)
            return


        # Top camera: find the fiducial or reference mark nearest the image centre.
        # ?mode=fiducial enforces solid bright disc + dark clearance ring (rejects vias/holes);
        # ?mode=auto (default) tries fiducial first and falls back to generic detect_round_mark.
        if path == "/api/vision/top-mark":
            mode = (qs.get("mode", ["auto"])[0] or "auto").lower()
            search_px = None
            expected_r_px = None
            try:
                if "search_px" in qs:
                    search_px = float(qs["search_px"][0])
                if "r_px" in qs:
                    expected_r_px = float(qs["r_px"][0])
            except Exception:
                pass
            with lock:
                gray = camera_state["top"].get("gray")
                online = camera_state["top"]["online"]
            res = {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "online": online}
            if gray is not None:
                raw = None
                if online and mode in ("fiducial", "auto"):
                    try:
                        got = frame_slots["top"].fresh(n=1, skip=0, timeout=0.45)
                        if got:
                            raw = got[0][1]
                    except Exception:
                        raw = None
                if mode == "fiducial":
                    res.update(detect_fiducial_disc(gray, raw=raw, search_px=search_px, expected_r_px=expected_r_px))
                elif mode == "circle":
                    r_fb = detect_round_mark(gray)
                    r_fb["kind"] = "circle"
                    res.update(r_fb)
                else:
                    r_fid = detect_fiducial_disc(gray, raw=raw, search_px=search_px, expected_r_px=expected_r_px)
                    if r_fid.get("detected"):
                        res.update(r_fid)
                    else:
                        r_fb = detect_round_mark(gray)
                        r_fb["kind"] = "circle"
                        res.update(r_fb)
                with lock:
                    top_mark.clear()
                    top_mark.update(res)
                    top_mark["t"] = time.time()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Top camera: detect exact centre of an SMT feeder pick pocket (rejects tape sprocket holes).
        if path == "/api/vision/feeder-pocket":
            mode = (qs.get("mode", ["auto"])[0] or "auto").lower()
            try:
                ppm = float(qs.get("ppm", [18.0])[0])
                search_mm = float(qs.get("search_mm", [4.5])[0])
            except Exception:
                ppm, search_mm = 18.0, 4.5
            with lock:
                gray = camera_state["top"].get("gray")
                if gray is not None:
                    gray = gray.copy()
                online = bool(camera_state["top"]["online"])
            raw = None
            if online:
                try:
                    got = frame_slots["top"].fresh(n=1, skip=0, timeout=0.45)
                    if got and got[0][1] is not None:
                        raw = got[0][1]
                except Exception:
                    raw = None
            res = {"ok": True, "online": online, "detected": False, "dx_px": 0.0, "dy_px": 0.0}
            if gray is not None or raw is not None:
                res.update(detect_feeder_pocket(gray, raw=raw, px_per_mm=ppm, search_mm=search_mm, mode=mode))
                with lock:
                    top_mark.clear()
                    top_mark.update(res)
                    top_mark["t"] = time.time()
            else:
                res["reason"] = "camera_offline"
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Top camera: 6MP close-up SMD pad-pair centre detector for exact per-part / multi-part board locking.
        if path == "/api/vision/part-center":
            pkg = (qs.get("pkg", ["C_0402"])[0] or "C_0402").strip()
            try:
                rot_d = float(qs.get("rot", [0.0])[0])
                bx_x = float(qs.get("bx_x", [0.0])[0])
                bx_y = float(qs.get("bx_y", [-1.0])[0])
                by_x = float(qs.get("by_x", [-1.0])[0])
                by_y = float(qs.get("by_y", [0.0])[0])
                xx = float(qs.get("xx", [-17.5])[0])
                xy = float(qs.get("xy", [0.0])[0])
                yx = float(qs.get("yx", [0.0])[0])
                yy = float(qs.get("yy", [-17.9])[0])
                search_mm = float(qs.get("search_mm", [3.5])[0])
                axis_auto = (qs.get("axis_auto", ["1"])[0] != "0")
            except Exception:
                rot_d, bx_x, bx_y, by_x, by_y = 0.0, 0.0, -1.0, -1.0, 0.0
                xx, xy, yx, yy, search_mm, axis_auto = -17.5, 0.0, 0.0, -17.9, 3.5, True
            with lock:
                gray = camera_state["top"].get("gray")
                if gray is not None:
                    gray = gray.copy()
                online = bool(camera_state["top"]["online"])
            raw = None
            if online:
                try:
                    got = frame_slots["top"].fresh(n=1, skip=0, timeout=0.45)
                    if got and got[0][1] is not None:
                        raw = got[0][1]
                except Exception:
                    raw = None
            res = {"ok": True, "online": online, "detected": False, "dx_px": 0.0, "dy_px": 0.0}
            if gray is not None or raw is not None:
                res.update(detect_part_pads_6mp(
                    gray, raw=raw, pkg=pkg, rot_deg=rot_d,
                    bx=(bx_x, bx_y), by=(by_x, by_y),
                    cam_xx=xx, cam_xy=xy, cam_yx=yx, cam_yy=yy,
                    search_mm=search_mm, axis_auto=axis_auto,
                ))
                if res.get("detected"):
                    with lock:
                        top_mark.clear()
                        top_mark.update(res)
                        top_mark["t"] = time.time()
            else:
                res["reason"] = "camera_offline"
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Top camera exposure/contrast stats for auto-lighting before board scan.
        if path == "/api/vision/top-exposure-stats":
            with lock:
                gray = camera_state["top"].get("gray")
                online = camera_state["top"]["online"]
                light_on = bool(camera_state["top"].get("light", False))
            if gray is None:
                res = {"online": online, "light": light_on}
            else:
                cands = detect_fiducial_candidates(gray)
                res = {
                    "online": online, "light": light_on,
                    "p10": round(float(np.percentile(gray, 10)), 1),
                    "p50": round(float(np.percentile(gray, 50)), 1),
                    "p90": round(float(np.percentile(gray, 90)), 1),
                    "p99": round(float(np.percentile(gray, 99)), 1),
                    "mean": round(float(gray.mean()), 1),
                    "std": round(float(gray.std()), 1),
                    "clip_hi_frac": round(float(np.mean(gray >= 250)), 4),
                    "fid_count": len(cands),
                    "best_score": round(float(cands[0]["score"]), 2) if cands else 0.0,
                }
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Board scan: begin a new mosaic & fiducial scan over [x_min..x_max, y_min..y_max].
        if path == "/api/vision/board-scan/begin":
            try:
                xmin = float(qs.get("x_min", [380])[0])
                xmax = float(qs.get("x_max", [620])[0])
                ymin = float(qs.get("y_min", [270])[0])
                ymax = float(qs.get("y_max", [455])[0])
                xx = float(qs.get("xx", [-18.5])[0])
                xy = float(qs.get("xy", [0])[0])
                yx = float(qs.get("yx", [0])[0])
                yy = float(qs.get("yy", [-18.1])[0])
                ppm = max(2.0, min(6.0, float(qs.get("ppm", [4.0])[0])))
                if xmax <= xmin + 10 or ymax <= ymin + 10:
                    raise ValueError("scan area too small")
                mw = max(64, min(1600, int(round((xmax - xmin) * ppm))))
                mh = max(64, min(1400, int(round((ymax - ymin) * ppm))))
                with lock:
                    board_scan.update({
                        "active": True,
                        "x_min": xmin, "x_max": xmax, "y_min": ymin, "y_max": ymax,
                        "ppm": ppm,
                        "cam": {"xx": xx, "xy": xy, "yx": yx, "yy": yy},
                        "canvas": np.zeros((mh, mw), dtype=np.uint8),
                        "dist": np.full((mh, mw), 1e12, dtype=np.float32),
                        "tiles": 0,
                        "candidates": [],
                        "result": None,
                    })
                res = {"ok": True, "w": mw, "h": mh, "ppm": ppm}
            except Exception as ex:
                res = {"ok": False, "error": str(ex)}
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Board scan: add current top-camera preview tile at gantry (gx, gy), stitch into mosaic, and collect fiducials.
        if path == "/api/vision/board-scan/tile":
            try:
                gx = float(qs.get("gx", [0])[0])
                gy = float(qs.get("gy", [0])[0])
                with lock:
                    gray = camera_state["top"].get("gray")
                    if gray is not None:
                        gray = gray.copy()
                    active = board_scan["active"]
                    cam = dict(board_scan["cam"])
                    xmin, ymin, ppm = board_scan["x_min"], board_scan["y_min"], board_scan["ppm"]
                if not active or gray is None:
                    res = {"ok": False, "error": "scan_not_active_or_offline"}
                else:
                    th, tw = gray.shape[:2]
                    tcx, tcy = tw / 2.0, th / 2.0
                    cands = detect_fiducial_candidates(gray)
                    new_mm = []
                    for c in cands:
                        px_mm, py_mm = _scan_px_to_mm(c["x"] - tcx, c["y"] - tcy, gx, gy, cam)
                        new_mm.append((px_mm, py_mm, c["r"], c["score"], c["contrast"]))
                    with lock:
                        canvas = board_scan["canvas"]
                        dmap = board_scan["dist"]
                        mh, mw = canvas.shape[:2]
                        # Bounding box of this tile in machine mm -> mosaic pixels
                        corners = [_scan_px_to_mm(u - tcx, v - tcy, gx, gy, cam) for u, v in ((0, 0), (tw - 1, 0), (tw - 1, th - 1), (0, th - 1))]
                        u1 = max(0, int(np.floor((min(p[0] for p in corners) - xmin) * ppm)))
                        u2 = min(mw, int(np.ceil((max(p[0] for p in corners) - xmin) * ppm)) + 1)
                        v1 = max(0, int(np.floor((min(p[1] for p in corners) - ymin) * ppm)))
                        v2 = min(mh, int(np.ceil((max(p[1] for p in corners) - ymin) * ppm)) + 1)
                        if u2 > u1 and v2 > v1:
                            mu, mv = np.meshgrid(np.arange(u1, u2, dtype=np.float32), np.arange(v1, v2, dtype=np.float32))
                            ox = gx - (xmin + mu / ppm)
                            oy = gy - (ymin + mv / ppm)
                            su = tcx + ox * cam["xx"] + oy * cam["yx"]
                            sv = tcy + ox * cam["xy"] + oy * cam["yy"]
                            valid = (su >= 2) & (su < tw - 3) & (sv >= 2) & (sv < th - 3)
                            sd2 = (su - tcx) ** 2 + (sv - tcy) ** 2
                            sub_d = dmap[v1:v2, u1:u2]
                            take = valid & (sd2 < sub_d)
                            if np.any(take):
                                sampled = cv2.remap(gray, su, sv, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
                                sub_c = canvas[v1:v2, u1:u2]
                                sub_c[take] = sampled[take]
                                sub_d[take] = sd2[take]
                        # Merge candidates within 2.0 mm (keeps best score & increments hit count)
                        all_c = board_scan["candidates"]
                        for px_mm, py_mm, r_px, sc, con in new_mm:
                            hit = None
                            for ex in all_c:
                                if np.hypot(ex["x_mm"] - px_mm, ex["y_mm"] - py_mm) < 2.0:
                                    hit = ex
                                    break
                            if hit is None:
                                all_c.append({"x_mm": px_mm, "y_mm": py_mm, "r_px": r_px, "score": sc, "contrast": con, "hits": 1})
                            else:
                                hit["hits"] += 1
                                if sc > hit["score"]:
                                    hit["x_mm"], hit["y_mm"], hit["r_px"], hit["score"], hit["contrast"] = px_mm, py_mm, r_px, sc, con
                        board_scan["tiles"] += 1
                        res = {"ok": True, "tiles": board_scan["tiles"], "tile_cands": len(new_mm), "total_cands": len(all_c)}
            except Exception as ex:
                res = {"ok": False, "error": str(ex)}
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Board scan: finish and solve best aligned 4-fiducial rectangle (or 3/2 fallback).
        if path == "/api/vision/board-scan/finish":
            with lock:
                cands = list(board_scan["candidates"])
                tiles = board_scan["tiles"]
                meta = {"x_min": board_scan["x_min"], "x_max": board_scan["x_max"], "y_min": board_scan["y_min"], "y_max": board_scan["y_max"], "ppm": board_scan["ppm"]}
            sol = solve_aligned_fiducials(cands)
            with lock:
                board_scan["result"] = sol
            res = {"ok": True, "tiles": tiles, "total_cands": len(cands), "result": sol, "meta": meta,
                   "candidates": [{"x_mm": round(c["x_mm"], 2), "y_mm": round(c["y_mm"], 2), "r_px": round(c["r_px"], 1), "score": round(c["score"], 1), "hits": c["hits"]} for c in sorted(cands, key=lambda x: x["score"], reverse=True)[:40]]}
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
            return

        # Board scan: live or finished stitched mosaic JPEG with fiducial markers overlaid.
        if path == "/api/vision/board-scan/image":
            with lock:
                canvas = board_scan["canvas"].copy() if board_scan["canvas"] is not None else None
                cands = list(board_scan["candidates"])
                sol = board_scan["result"]
                xmin, ymin, ppm = board_scan["x_min"], board_scan["y_min"], board_scan["ppm"]
            if canvas is None:
                self.send_response(404)
                self.end_headers()
                return
            vis = cv2.cvtColor(canvas, cv2.COLOR_GRAY2BGR)
            for c in cands:
                u, v = int(round((c["x_mm"] - xmin) * ppm)), int(round((c["y_mm"] - ymin) * ppm))
                cv2.circle(vis, (u, v), max(3, int(round(c["r_px"] * ppm / 18.0))), (0, 200, 255), 1)
            if sol and sol.get("marks"):
                pts_uv = [(int(round((m["x_mm"] - xmin) * ppm)), int(round((m["y_mm"] - ymin) * ppm))) for m in sol["marks"]]
                if len(pts_uv) == 4:
                    cv2.polylines(vis, [np.array(pts_uv, dtype=np.int32)], True, (80, 255, 80), 2)
                for idx, (m, (u, v)) in enumerate(zip(sol["marks"], pts_uv)):
                    col = (0, 180, 255) if m.get("predicted") else (80, 255, 80)
                    cv2.circle(vis, (u, v), 8, col, 2)
                    cv2.drawMarker(vis, (u, v), col, cv2.MARKER_CROSS, 14, 1)
                    cv2.putText(vis, f"M{idx + 1}", (u + 10, v - 6), cv2.FONT_HERSHEY_SIMPLEX, 0.55, col, 2)
            _, jpg = cv2.imencode('.jpg', vis, [int(cv2.IMWRITE_JPEG_QUALITY), 85])
            self.send_response(200)
            self.send_header('Content-Type', 'image/jpeg')
            self.send_header('Cache-Control', 'no-store')
            self.end_headers()
            self.wfile.write(jpg.tobytes())
            return

        # 4. Snapshots
        # --- Placement image archive ----------------------------------------------
        # Photograph what a camera sees now and bind it to a placement.
        #   /api/evidence/capture?cam=bottom&kind=pick_verify&refdes=R47&nozzle=3&feeder=17&outcome=ok
        # Every field but cam and kind is optional and is omitted from the record when
        # not supplied, never defaulted.
        if path == "/api/evidence/capture":
            cam_key = "top" if qs.get("cam", ["bottom"])[0] == "top" else "bottom"
            kind = qs.get("kind", ["manual"])[0]
            meta = {k: qs.get(k, [None])[0]
                    for k in ("refdes", "nozzle", "feeder", "seq", "outcome", "board", "note")}
            result = capture_evidence(cam_key, kind, meta)
            self.send_response(200 if result.get("success") else 503)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(result, ensure_ascii=False).encode('utf-8'))
            return

        # The review list, newest first.
        #   /api/evidence/records?limit=60&outcome=reject&refdes=R47&nozzle=3&kind=pick_verify
        if path == "/api/evidence/records":
            try:
                limit = max(1, min(500, int(qs.get("limit", ["60"])[0])))
            except Exception:
                limit = 60
            filters = {k: qs.get(k, [None])[0]
                       for k in ("outcome", "refdes", "nozzle", "feeder", "kind", "cam")}
            recs = _read_records(limit=limit, **filters)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps({"records": recs, "kinds": list(EVIDENCE_KINDS)},
                                        ensure_ascii=False).encode('utf-8'))
            return

        # One archived image by its own hash. 410 when retention has evicted it: the
        # record still exists and still names it, so "pruned" and "never existed" are
        # different answers and the screen says which.
        if path.startswith("/api/evidence/image/"):
            digest = path.rsplit("/", 1)[-1].lower()
            img_path = _image_path(digest)
            if img_path is None:
                self.send_response(400)
                self.end_headers()
                self.wfile.write(b"not a sha-256 hex digest")
                return
            if not os.path.exists(img_path):
                self.send_response(410)
                self.send_header('Content-Type', 'application/json')
                self.end_headers()
                self.wfile.write(json.dumps({"error": "image pruned under retention",
                                             "image": digest}).encode('utf-8'))
                return
            with open(img_path, "rb") as f:
                blob = f.read()
            self.send_response(200)
            self.send_header('Content-Type', 'image/jpeg')
            self.send_header('Content-Length', str(len(blob)))
            # Content-addressed, so the bytes behind a URL can never change.
            self.send_header('Cache-Control', 'public, max-age=31536000, immutable')
            self.end_headers()
            self.wfile.write(blob)
            return

        if path == "/api/evidence/stats":
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(_evidence_stats()).encode('utf-8'))
            return

        if path == "/api/evidence/prune":
            result = _prune_images()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(result).encode('utf-8'))
            return

        if path in ("/api/camera/top/focus-score", "/api/camera/bottom/focus-score"):
            cam_key = "top" if "/top/" in path else "bottom"
            with lock:
                frame = camera_state[cam_key].get("frame")
                online = camera_state[cam_key].get("online")
                gray = camera_state[cam_key].get("gray")
            if not online or (frame is None and gray is None):
                self.send_response(503)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({"ok": False, "reason": "no_frame", "cam": cam_key}).encode("utf-8"))
                return
            try:
                img = gray
                if img is None:
                    arr = np.frombuffer(frame, dtype=np.uint8)
                    img = cv2.imdecode(arr, cv2.IMREAD_GRAYSCALE)
                elif len(getattr(img, "shape", ()) or ()) == 3:
                    img = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
                gx = cv2.Sobel(img, cv2.CV_64F, 1, 0, ksize=3)
                gy = cv2.Sobel(img, cv2.CV_64F, 0, 1, ksize=3)
                ten = float(np.mean(gx * gx + gy * gy))
                mean = float(np.mean(img))
                body = {"ok": True, "cam": cam_key, "tenengrad": ten, "mean": mean}
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps(body).encode("utf-8"))
            except Exception as e:
                self.send_response(500)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(json.dumps({"ok": False, "reason": "score_failed", "detail": str(e)}).encode("utf-8"))
            return

        if path in ("/snapshot/top", "/snapshot/bottom"):
            cam_key = "top" if "top" in path else "bottom"
            try:
                z_req = max(1.0, min(8.0, float(qs.get("zoom", ["1"])[0])))
            except Exception:
                z_req = 1.0
            with lock:
                frame = camera_state[cam_key]["frame"]
                full_top = camera_state["top"].get("full") if (cam_key == "top" and z_req > 1.01) else None
                mk_snap = dict(top_mark) if (cam_key == "top" and z_req > 1.01) else None
            if full_top is not None:
                cimg = _render_top_view(full_top, z_req, mk_snap)
                _, jpeg_z = cv2.imencode('.jpg', cimg, [int(cv2.IMWRITE_JPEG_QUALITY), 84])
                frame = jpeg_z.tobytes()
            if frame:
                self.send_response(200)
                self.send_header('Content-Type', 'image/jpeg')
                self.send_header('Content-Length', str(len(frame)))
                self.end_headers()
                self.wfile.write(frame)
            else:
                self.send_response(503)
                self.end_headers()
            return

        # 5. MJPEG Live Video Streams (supports lossless 6MP digital zoom via /stream/top?zoom=1..8)
        if path in ("/stream/top", "/stream/bottom", "/stream/calib"):
            is_calib = (path == "/stream/calib") or (qs.get("calib", ["0"])[0] == "1")
            cam_key = "top" if "top" in path else "bottom"
            try:
                z_req = max(1.0, min(8.0, float(qs.get("zoom", ["1"])[0])))
            except Exception:
                z_req = 1.0
            self.send_response(200)
            self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=frame')
            self.end_headers()

            while True:
                try:
                    full_top = None
                    mk_live = None
                    with lock:
                        if is_calib and camera_state["bottom"]["calib_frame"]:
                            frame = camera_state["bottom"]["calib_frame"]
                        elif cam_key == "top" and z_req > 1.01 and camera_state["top"].get("full") is not None:
                            full_top = camera_state["top"]["full"]
                            mk_live = dict(top_mark)
                            frame = camera_state["top"]["frame"]
                        else:
                            frame = camera_state[cam_key]["frame"]
                        online = camera_state[cam_key]["online"]

                    if full_top is not None and online:
                        cimg = _render_top_view(full_top, z_req, mk_live)
                        _, jpeg_z = cv2.imencode('.jpg', cimg, [int(cv2.IMWRITE_JPEG_QUALITY), 84])
                        frame = jpeg_z.tobytes()

                    if frame is None or not online:
                        blank = np.zeros((480, 640, 3), dtype=np.uint8)
                        cv2.putText(blank, f"Connecting {cam_key.upper()} Camera...", (140, 240), cv2.FONT_HERSHEY_SIMPLEX, 0.8, (0, 200, 255), 2)
                        _, jpeg = cv2.imencode('.jpg', blank)
                        frame = jpeg.tobytes()

                    self.wfile.write(b'--frame\r\n')
                    self.send_header('Content-Type', 'image/jpeg')
                    self.send_header('Content-Length', str(len(frame)))
                    self.end_headers()
                    self.wfile.write(frame)
                    self.wfile.write(b'\r\n')
                    time.sleep(0.04) # ~25 fps
                except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
                    break
            return

        self.send_response(404)
        self.end_headers()

def main():
    print(f"Starting SMT Dual-Camera & Micron Calibration Service on port {PORT}...")
    
    worker_top = CameraWorker(MV_GIGE_DEVICE, "top", 0)
    worker_top.start()

    worker_bottom = CameraWorker(MV_USB_DEVICE, "bottom", 0)
    worker_bottom.start()

    # Threaded: every MJPEG stream is an endless response, and a single-threaded server
    # served the first one and then nothing else (no second stream, no API call).
    ThreadingHTTPServer.daemon_threads = True
    server = ThreadingHTTPServer(('127.0.0.1', PORT), StreamHandler)
    print(f"Streams Live:\n  Top Camera:    http://localhost:{PORT}/stream/top\n  Bottom Camera: http://localhost:{PORT}/stream/bottom\n  Micron Zoom:   http://localhost:{PORT}/stream/calib")
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass

if __name__ == '__main__':
    main()
