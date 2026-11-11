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
    "top": {"exposure": None, "gain": None, "contrast": 1.0, "brightness": 0, "dirty": False, "sdk": {}},
    "bottom": {"exposure": None, "gain": None, "contrast": 1.0, "brightness": 0, "dirty": False, "sdk": {}},
}

def apply_sdk_settings(cam, key):
    st = cam_settings[key]
    res = {}
    # None = hand the value back to the camera (continuous auto = 2), once it was ever set here.
    if st["exposure"] is not None:
        res["ExposureAuto"] = cam.MV_CC_SetEnumValue("ExposureAuto", 0)
        res["ExposureTime"] = cam.MV_CC_SetFloatValue("ExposureTime", float(st["exposure"]))
        st["touched_exp"] = True
    elif st.get("touched_exp"):
        res["ExposureAuto"] = cam.MV_CC_SetEnumValue("ExposureAuto", 2)
    if st["gain"] is not None:
        res["GainAuto"] = cam.MV_CC_SetEnumValue("GainAuto", 0)
        res["Gain"] = cam.MV_CC_SetFloatValue("Gain", float(st["gain"]))
        st["touched_gain"] = True
    elif st.get("touched_gain"):
        res["GainAuto"] = cam.MV_CC_SetEnumValue("GainAuto", 2)
    st["sdk"] = {k: hex(v) for k, v in res.items()}
    st["dirty"] = False

# Top camera reference-mark detection (used to refine the gantry datum).
# Works on the 960x640 preview; offsets are in those pixels, positive = right / down.
# The mark is any fixed round feature on the frame (screw head, hole, round sticker): the
# round blob closest to the image centre wins.
top_mark = {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "t": 0.0}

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

# Head-backend step S13 (docs/HEAD-BACKEND.md section 3.6; docs/SAFETY-RESIDUALS.md, step S13; pending decision 14). The upper lamp's frames
# (1025q on, 1025k off) go to the vendor head board, and under a head-PLC backend that board is out and the PLC has no lamp output, so they must not be
# sent: a datagram to 192.168.2.116 would be a frame to a board this machine no longer has on that path. head_backend_file() is the file this script
# reads: the environment variable SMT_HEAD_BACKEND_FILE when it is set, else head-backend.json beside this script. Combined review fix (docs/SAFETY-RESIDUALS.md,
# 2026-11-05, "combined review fixes: server", report item r1-37): the earlier comment here said that the launcher sets that variable to the file the server uses. That
# was FALSE. The server ignores the variable and reads only the head-backend.json beside machine-state.json, and Launch-SMT-Studio.ps1 sets nothing. The readers that
# honour the variable are this script, test-leds.ps1 and the Rust console; with the variable unset all of them read the file beside their own program, which is the
# server's file only while they sit in one folder. Which reader should win is the owner's call (not decided), and nothing here changes where any reader looks.
# head_backend_is_vendor() is True only when the head is the vendor board: no such file, or a file that passes the resolver's own
# first checks (a JSON object, no key but schema, head, plc and link, schema the integer 1, head.backend a string, no two names that differ only in case) and says
# vendor-udp. A file that is present and unreadable, not JSON, not an object, or says anything else (a PLC backend, an unknown name, or a shape the server would
# refuse) is NOT vendor: the head part then fails toward not sending. Nothing here sends anything, and none of it is a safety function.
# Report items r1-38, g1-10 and g1-25 (combined review fixes, group server). (1) The first answer is kept for the life of the process (a restart reads the file again),
# as the server keeps its own: HEAD-BACKEND section 1.3 has no auto-switch. The file is still read on later calls, but a later reading can only turn "vendor" into "not
# vendor" and never the reverse, so this script cannot start sending head frames that it was not sending at its start (a deleted file on a PLC machine), and a file
# edited to a PLC backend stops them at once, which is the direction that sends nothing. (2) The bytes are decoded as the server decodes them (File.ReadAllText:
# a UTF-32, UTF-16 or UTF-8 byte order mark is honoured), so a vendor-udp file written by Windows PowerShell 5.1 as UTF-16 is vendor here too. (3) A document with two
# names that differ only in case is refused, as the server's ConvertFrom-Json refuses it.
# Regression review fix (docs/SAFETY-RESIDUALS.md, 2026-11-06, "regression review fixes: server", report rank 23): a file that the server refuses must never read as vendor
# here. Python's json reads three things the server refuses: the constants NaN, Infinity and -Infinity (parse_constant now raises; the server's strict pre-filter,
# Test-HeadStrictObjectText, refuses a bare word and a number outside the JSON grammar), a property with an EMPTY name (no_case_variant_names refuses it; the server's
# ConvertFrom-Json does, at any depth), and nesting deeper than 1024 levels (head_backend_nests_too_deep; the server's ConvertFrom-Json has a default depth of 1024, while
# Python's own limit depends on its version). strict=True is stated: a raw character below 0x20 inside a string is refused, as the server does. Every one of these is a refusal, so
# the reading can only turn "vendor" into "not vendor". scripts/fixtures/head_backend_samples.json is the table of sample files that this reading and the server's are both
# tested against (head-plc/host/test_head_camera_lamp.py here, scripts/test_head_backend_resolve.ps1 there). Not verified: Windows PowerShell 5.1's parser, which differs.
# WARNING A lamp is not a safety device, and this is a host check that may itself have failed. The standing residuals are unchanged: a
# single-channel E-stop that needs a person; no external device monitoring (EDM); no guard interlock; no controller- or drive-enforced travel
# limit; Y1/Y2 racking undetected; the vendor boards acknowledge nothing; the effect of 106r on a Z lift is unproven. A dark upper lamp degrades vision.
HEAD_BACKEND_TOP_KEYS = ("schema", "head", "plc", "link")
# The deepest nesting that the server's ConvertFrom-Json takes (its default depth, pwsh 7: 1024 levels resolve, 1025 are refused). The top-level object is level one.
HEAD_BACKEND_MAX_DEPTH = 1024
LAMP_NO_DRIVER_TEXT = ("Upper lamp has no driver: the vendor head board is out and the head PLC has no lamp output. "
                       "The lamp was not switched.")


def head_backend_file():
    """The head-backend.json path: the environment variable SMT_HEAD_BACKEND_FILE when it is set and not empty, else head-backend.json beside this script."""
    env = os.environ.get("SMT_HEAD_BACKEND_FILE")
    if env:
        return env
    return os.path.join(os.path.dirname(os.path.abspath(__file__)), "head-backend.json")


def decode_head_backend_bytes(raw):
    """The text of the bytes of head-backend.json, decoded as the server decodes them (System.IO.File.ReadAllText): a UTF-32 byte order mark, a UTF-16 one or the UTF-8 one is
    honoured and stripped, and without one the bytes are UTF-8. Bytes that do not decode raise, and the caller reads that as 'not vendor'."""
    if raw[:4] == b"\xff\xfe\x00\x00" or raw[:4] == b"\x00\x00\xfe\xff":
        return raw.decode("utf-32")
    if raw[:2] == b"\xff\xfe" or raw[:2] == b"\xfe\xff":
        return raw.decode("utf-16")
    return raw.decode("utf-8-sig")


def refuse_json_constant(name):
    """parse_constant: json.loads reads NaN, Infinity and -Infinity unless told otherwise; the server's strict pre-filter refuses all three (rank 23), so this raises."""
    raise ValueError("JSON has no constant %s" % name)


def head_backend_nests_too_deep(text):
    """Whether the JSON text nests deeper than HEAD_BACKEND_MAX_DEPTH levels (brackets and braces outside strings; the top-level object is level one). Python's json has
    a limit of its own that depends on the version (3.8 refuses from about 1000 levels, 3.13 takes thousands), the server's is 1024, so the limit is counted here, before the parse."""
    depth = 0
    in_string = False
    escaped = False
    for ch in text:
        if in_string:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
        elif ch == '"':
            in_string = True
        elif ch == "[" or ch == "{":
            depth += 1
            if depth > HEAD_BACKEND_MAX_DEPTH:
                return True
        elif ch == "]" or ch == "}":
            depth -= 1
    return False


def no_case_variant_names(pairs):
    """object_pairs_hook: an object with two names that differ only in case is refused (the server's ConvertFrom-Json refuses it), and so is an empty name (it refuses that too, at
    any depth); the same name twice is the last one, as before."""
    spelt = {}
    for name, _value in pairs:
        if name == "":
            raise ValueError("an empty property name")
        folded = name.casefold()
        if folded in spelt and spelt[folded] != name:
            raise ValueError("two names that differ only in case: %r and %r" % (spelt[folded], name))
        spelt[folded] = name
    return dict(pairs)


def read_head_backend_is_vendor():
    """One reading of the file (see the comment above): True only when it says the head is the vendor board."""
    path = head_backend_file()
    try:
        with open(path, "rb") as f:
            raw = f.read()
    except FileNotFoundError:
        return True
    except Exception:
        return False
    try:
        text = decode_head_backend_bytes(raw)
        if head_backend_nests_too_deep(text):
            return False
        doc = json.loads(text, object_pairs_hook=no_case_variant_names, parse_constant=refuse_json_constant, strict=True)
    except Exception:
        return False
    if not isinstance(doc, dict):
        return False
    if any(k not in HEAD_BACKEND_TOP_KEYS for k in doc):
        return False
    schema = doc.get("schema")
    if isinstance(schema, bool) or not isinstance(schema, int) or schema != 1:
        return False
    head = doc.get("head")
    if not isinstance(head, dict):
        return False
    return head.get("backend") == "vendor-udp"


# The first reading, kept (report item r1-38): empty until the first call, then one bool. main() makes that first call at start.
HEAD_BACKEND_AT_START = []


def head_backend_is_vendor():
    """True only when the head is the vendor board: the reading at this process's start AND the reading now. A later reading can only refuse (see the comment above)."""
    now = read_head_backend_is_vendor()
    if not HEAD_BACKEND_AT_START:
        HEAD_BACKEND_AT_START.append(now)
    return HEAD_BACKEND_AT_START[0] and now


def set_camera_light(target, state_on):
    """Switches the lamps for target. Returns None when every part of the request was taken, else the refusal {"ok": False, "code": "lamp_no_driver",
    "error": text}: the head part (upper, top, or the head half of both) is refused, with nothing sent to HEAD_IP, when the head is not the vendor board.
    The lower part is unchanged and is handled in both cases."""
    refusal = None
    if target in ("upper", "top", "both"):
        if head_backend_is_vendor():
            cmd = "1025q" if state_on else "1025k"
            send_udp(HEAD_IP, HEAD_PORT, cmd)
            camera_state["top"]["light"] = state_on
        else:
            refusal = {"ok": False, "code": "lamp_no_driver", "error": LAMP_NO_DRIVER_TEXT}
    if target in ("lower", "bottom", "both"):
        cmd = "10190q" if state_on else "10190k"
        send_udp(GANTRY_IP, GANTRY_PORT, cmd)
        camera_state["bottom"]["light"] = state_on
    return refusal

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

        while self.running:
            if cam_settings[self.cam_key]["dirty"]:
                apply_sdk_settings(cam, self.cam_key)
            ret = cam.MV_CC_GetOneFrameTimeout(data_buf, len(data_buf), frame_info, 1000)
            if ret == 0:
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
                    color_img = cv2.cvtColor(preview, cv2.COLOR_GRAY2BGR)
                    ch, cw = color_img.shape[:2]
                    cx, cy = cw // 2, ch // 2
                    with lock:
                        camera_state["top"]["gray"] = preview
                        mk = dict(top_mark)
                    # Show the last detected mark for 1.5 s.
                    if mk["detected"] and time.time() - mk["t"] < 1.5:
                        mx, my = int(cx + mk["dx_px"]), int(cy + mk["dy_px"])
                        cv2.circle(color_img, (mx, my), max(4, int(mk["r_px"])), (0, 0, 255), 2)
                        cv2.drawMarker(color_img, (mx, my), (0, 0, 255), cv2.MARKER_CROSS, 16, 2)
                    
                    # Top camera crosshair
                    cv2.line(color_img, (cx, 0), (cx, ch), (0, 255, 120), 1)
                    cv2.line(color_img, (0, cy), (cw, cy), (0, 255, 120), 1)
                    cv2.circle(color_img, (cx, cy), 20, (0, 255, 120), 1)
                    cv2.circle(color_img, (cx, cy), 40, (0, 200, 255), 1)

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

                    # Computer Vision: Nozzle Tip Centering
                    blur = cv2.GaussianBlur(calib_view, (7, 7), 2)
                    _, thresh = cv2.threshold(blur, 45, 255, cv2.THRESH_BINARY_INV)
                    contours, _ = cv2.findContours(thresh, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
                    
                    detected = False
                    dx_um, dy_um = 0.0, 0.0
                    r_um = 0.0

                    if contours:
                        # Find round contour near center
                        best_c = None
                        best_dist = 999999
                        for c in contours:
                            area = cv2.contourArea(c)
                            if 300 < area < 50000:
                                (fx, fy), fradius = cv2.minEnclosingCircle(c)
                                dist = np.hypot(fx - ccx, fy - ccy)
                                if dist < best_dist:
                                    best_dist = dist
                                    best_c = (int(fx), int(fy), int(fradius))

                        if best_c and best_dist < 180:
                            bx, by, br = best_c
                            detected = True
                            scale_factor = crop_w / ccw
                            dx_px = (bx - ccx) * scale_factor
                            dy_px = (by - ccy) * scale_factor
                            dx_um = round(dx_px * MICRONS_PER_PIXEL, 1)
                            dy_um = round(dy_px * MICRONS_PER_PIXEL, 1)
                            r_um = round(br * scale_factor * MICRONS_PER_PIXEL, 1)

                            # Draw detected circle & center in bright cyan
                            cv2.circle(calib_color, (bx, by), br, (255, 255, 0), 2)
                            cv2.circle(calib_color, (bx, by), 3, (0, 255, 255), -1)
                            cv2.line(calib_color, (ccx, ccy), (bx, by), (255, 100, 0), 1)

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
        # The camera is stopped, closed and released by capture_loop's finally.


# =======================================================================================
# /api/v2 - measurements on fresh raw frames (plan0201 section 5.1)
# =======================================================================================
# GET, read-only, no state change:
#   /api/v2/health?cam=bottom                 can this camera be measured on, and if not, why
#   /api/v2/dots?cam=top&pitch_mm=1.0         one plate image: the fit_plate summary
#   /api/v2/tip?cam=bottom&near=u,v           the nozzle tip, sub-pixel
#   /api/v2/focus?cam=bottom&frames=3         the detection-free focus score of the bottom camera's
#                                             middle (vision_core.focus_stats): the median of N fresh
#                                             frames. No tip detection, no bottom map (it is not held
#                                             to any calibration's camera or size), and NEVER a
#                                             refusal for 'not settled' (settled false comes back with
#                                             the number, so an operator focusing by hand sees it);
#                                             focus_dark / focus_no_signal when there is nothing to score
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
#                                 r_cal) and part_verify (the residuals: disposition report), and
#                                 focus (the nozzle-tip autofocus: disposition report, no bottom map,
#                                 no gantry move; Z only - see vision_session.plan_focus)
#   /api/v2/session/<id>/sample   {i, status} -> the settled fresh frames of step i measured:
#                                 {ok, live, replace_remaining?, insert?} or {ok false, reason,
#                                 detail, abort}
#   /api/v2/session/<id>/finish   fit, verdict, store -> {ok, record_id, result, verdict,
#                                 activated, images}; an ok verdict is activated at once. A part
#                                 (disposition evidence) answers {ok, verdict, reason, detail, r_steps,
#                                 gantry_add_mm, rotate_deg_actual, sigma_um, evidence_ids, result}:
#                                 its verdict is stored as evidence (pick_verify or pick_reject), nothing
#                                 is activated, and a reject carries no correction numbers. A report
#                                 (part_verify, focus) stores nothing and answers {ok, verdict, reason,
#                                 detail, result}: part_verify's verdict is "report" with reason null;
#                                 focus gives "ok" or "fail" with the check that blocked as the reason.
#   /api/v2/session/<id>/cancel   ends the session (and stops nothing that is moving)
#   /api/v2/cal/activate?id=      makes a warn-level record active; a fail-level one is refused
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
    # the focus route (the autofocus's score, read by the monitor): nothing to score
    "focus_dark", "focus_no_signal",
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
    sharpness or focus spread is a fraction of the mean, not pixels).
    tol: a number, or a function of the frames' results when the tolerance depends on them (the
    focus score's does: it is wider where the score is small against its noise).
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
        limit = tol(res) if callable(tol) else tol
        elapsed = time.monotonic() - t0
        if spread <= limit:     # a NaN spread is never settled
            return got, res, float(spread), elapsed
        if elapsed >= SETTLE_TIMEOUT_S:
            extra = {"what": what} if what else {}
            if what not in ("sharpness", "focus"):
                # What the last attempt's frames were, so a reader can tell a tip that moved from a detector that
                # changed its mind (cause: candidate | soft_edge | moving; frames: u, v, r_px, ... of each).
                extra.update(vcore.settle_cause(res) or {})
            if callable(tol):
                limit = round(limit, 4) if math.isfinite(limit) else None
            raise _V2Refusal(200, "not_settled", cam=cam, t=round(elapsed, 2),
                             spread=round(spread, 3) if math.isfinite(spread) else None, tol=limit, **extra)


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


def _v2_focus(qs):
    """GET /api/v2/focus?cam=bottom&frames=3: the detection-free focus score of the middle of the camera's
    picture (vision_core.focus_stats, its central 60 %), the median of N fresh frames. For the operator who
    focuses by hand: it needs no tip to be found, no bottom map and no session, and it NEVER refuses for 'not
    settled' - the frames' spread and the tolerance come back with settled true or false, beside the number;
    settled is null (and resolved false) where the score does not stand clear of its own noise
    (vision_core.focus_depth), since a flag about a number that means nothing means nothing either.
    focus_dark (ok false, detail {cam, mean, min}) when the middle is darker than FOCUS_MEAN_MIN;
    focus_no_signal when a frame has no finite score; the usual camera refusals (camera_stale, pixel_format,
    image_size_changed within the request, camera_reconnected) are unchanged. It is NOT held to any calibration
    record's camera or image size (check_identity False, as every session is not): a score needs no bottom map, and
    a stale record must not stop the one tool that works without one. Sends no motion and stores nothing.
    SIMULATED only: no frame of this machine's camera has been scored."""
    cam = _q_cam(qs, "bottom")
    n = _q_frames(qs, cam)
    t0 = time.monotonic()
    got = _fresh_frames(cam, n, check_identity=False)
    stats = []
    for seq, img, _meta in got:
        try:
            stats.append(vcore.focus_stats(img))
        except ValueError as e:
            raise _V2Refusal(200, "focus_no_signal", cam=cam, seq=seq, why="unusable_frame", error=str(e))
    problems = [vcore.frame_problem(st) for st in stats]
    low = min(st["mean"] for st in stats)
    if "dark" in problems:
        raise _V2Refusal(200, "focus_dark", cam=cam, mean=round(low, 2), min=vcore.FOCUS_MEAN_MIN)
    if "no_signal" in problems:
        raise _V2Refusal(200, "focus_no_signal", cam=cam, why="not_finite", mean=round(low, 2))
    dep = vcore.focus_depth(stats)
    sig_n = sorted(st["sig_n"] for st in stats)[len(stats) // 2]
    out = {"ok": True, "cam": cam, "score": dep["score"], "sigma": dep["sigma"], "mean": dep["mean"], "sat": dep["sat"],
           "sig_n": sig_n, "roi": [int(t) for t in stats[-1]["roi"]], "frames": len(got), "spread": dep["spread"],
           "tol": dep["tol"], "resolved": dep["resolved"],
           # settled means something only where the score stands clear of its own noise: on a textureless field the
           # tolerance is infinite and the flag would read true of a number that is noise; there it is null (unknown)
           "settled": dep["settled"] if dep["resolved"] else None}
    out.update(_frames_block(got, dep["spread"], time.monotonic() - t0))
    out.pop("spread_px", None)      # a fraction of the score here, not pixels
    return 200, out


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


def _focus_spread(res):
    """The focus score's spread over the frames of one depth (vision_core.focus_spread of their V). A frame
    the session will judge unusable (dark, no signal: its `problem`) makes the depth settled AT ONCE, so the
    session ends the scan on it instead of this call waiting for frames that will never agree."""
    if any(r.get("problem") for r in res):
        return 0.0
    return vcore.focus_spread([r["v"] for r in res])


def _focus_tol(res):
    """The tolerance of _focus_spread for these frames: vision_core.focus_settle_tol of the pessimistic noise
    and the median score - at least FOCUS_SETTLE_REL, more far from focus where the score is small against
    its noise."""
    if any(r.get("problem") for r in res):
        return 1.0
    return vcore.focus_depth(res)["tol"]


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
    SHARP_SETTLE_REL, and the autofocus's score vision_core.focus_settle_tol (noise-aware)."""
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
        elif spec["what"] == "focus":
            # The autofocus (vision_session.FocusSession): the score's spread over the frames, held to a
            # tolerance that depends on the frames (noise-aware). A frame that does not settle ends the run
            # as not_settled (what focus) - at the nozzle's last sent depth; nothing here retries.
            spread_of, tol = _focus_spread, _focus_tol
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
            # part_verify and the autofocus: the report, with the verdict, reason and detail the session
            # gave (part_verify's are "report", None and {} - its answer is unchanged). Nothing is stored
            # and nothing is corrected. A focus FAIL is still ok true here: the report was made; the
            # verdict says what blocked it, and the nozzle was already sent back to the hand-set depth.
            _session_drop(live)
            return 200, {"ok": True, "session_id": sid, "kind": fin["kind"], "disposition": "report",
                         "verdict": fin["verdict"], "reason": fin.get("reason"), "detail": fin.get("detail") or {},
                         "result": fin["result"]}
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


_V2_GET = {
    "/api/v2/health": _v2_health,
    "/api/v2/dots": _v2_dots,
    "/api/v2/tip": _v2_tip,
    "/api/v2/focus": _v2_focus,
    "/api/v2/cal/active": _v2_cal_active,
    "/api/v2/cal/history": _v2_cal_history,
}
# path -> handler(qs, body_dict)
_V2_POST = {
    "/api/v2/session/begin": _v2_session_begin,
    "/api/v2/cal/activate": _v2_cal_activate,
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
            refusal = set_camera_light(target, state)
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            if refusal is not None:
                # Step S13: success and ok are both false, so a caller that reads either one sees the refusal; the lower part, if any, was switched.
                answer = {"success": False, "ok": False, "code": refusal["code"], "error": refusal["error"], "target": target, "state": state}
                self.wfile.write(json.dumps(answer).encode('utf-8'))
                return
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

        # Top camera: find the reference mark nearest the image centre.
        if path == "/api/vision/top-mark":
            with lock:
                gray = camera_state["top"].get("gray")
                online = camera_state["top"]["online"]
            res = {"detected": False, "dx_px": 0.0, "dy_px": 0.0, "r_px": 0.0, "online": online}
            if gray is not None:
                res.update(detect_round_mark(gray))
                with lock:
                    top_mark.update(res)
                    top_mark["t"] = time.time()
            self.send_response(200)
            self.send_header('Content-Type', 'application/json')
            self.end_headers()
            self.wfile.write(json.dumps(res).encode('utf-8'))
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

        if path in ("/snapshot/top", "/snapshot/bottom"):
            cam_key = "top" if "top" in path else "bottom"
            with lock:
                frame = camera_state[cam_key]["frame"]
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

        # 5. MJPEG Live Video Streams
        if path in ("/stream/top", "/stream/bottom", "/stream/calib"):
            is_calib = (path == "/stream/calib") or (qs.get("calib", ["0"])[0] == "1")
            cam_key = "top" if "top" in path else "bottom"
            self.send_response(200)
            self.send_header('Content-Type', 'multipart/x-mixed-replace; boundary=frame')
            self.end_headers()

            while True:
                try:
                    with lock:
                        if is_calib and camera_state["bottom"]["calib_frame"]:
                            frame = camera_state["bottom"]["calib_frame"]
                        else:
                            frame = camera_state[cam_key]["frame"]
                        online = camera_state[cam_key]["online"]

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
                except (BrokenPipeError, ConnectionResetError):
                    break
            return

        self.send_response(404)
        self.end_headers()

def main():
    print(f"Starting SMT Dual-Camera & Micron Calibration Service on port {PORT}...")
    # Report item r1-38: the head-backend reading that the upper lamp keeps for the life of this process is taken here, at the start.
    print("Upper lamp: " + ("vendor head board" if head_backend_is_vendor() else "no driver (head-backend.json does not say vendor-udp)"))
    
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
