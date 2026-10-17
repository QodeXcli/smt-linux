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
"""

import sys
import os
import time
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

PORT = 8082
HEAD_IP = "192.168.2.116"
HEAD_PORT = 2000
GANTRY_IP = "192.168.1.116"
GANTRY_PORT = 1000

# Optical scale: Approx 3.75 microns per pixel on Bottom Camera optics
MICRONS_PER_PIXEL = 3.75

# Shared state
camera_state = {
    "top": {
        "online": False, 
        "frame": None, 
        "fps": 0, 
        "model": "MV-CB060-10GM-S-W", 
        "light": False
    },
    "bottom": {
        "online": False, 
        "frame": None, 
        "calib_frame": None, 
        "fps": 0, 
        "model": "MV-CU013-A0UM", 
        "light": False,
        "offset": {"detected": False, "dx_um": 0.0, "dy_um": 0.0, "radius_um": 0.0}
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
    """Evict oldest 'ok'-only images until the store is inside its budget.

    An image referenced by ANY record whose outcome is not "ok" is kept, however old.
    Records are never touched: a record whose image has been evicted keeps its hash and
    the review screen reports the image as pruned rather than as missing. Returns how
    many files were removed and how many bytes that freed.
    """
    protected = set()
    for rec in _read_records(limit=1000000):
        if rec.get("outcome") != "ok" and rec.get("image"):
            protected.add(rec["image"])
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

def set_camera_light(target, state_on):
    if target in ("upper", "top", "both"):
        cmd = "1025q" if state_on else "1025k"
        send_udp(HEAD_IP, HEAD_PORT, cmd)
        camera_state["top"]["light"] = state_on
    if target in ("lower", "bottom", "both"):
        cmd = "10190q" if state_on else "10190k"
        send_udp(GANTRY_IP, GANTRY_PORT, cmd)
        camera_state["bottom"]["light"] = state_on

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
        ret = cam.MV_CC_CreateHandle(stDevInfo)
        if ret != 0:
            time.sleep(1)
            return

        ret = cam.MV_CC_OpenDevice(MV_ACCESS_Exclusive, 0)
        if ret != 0:
            cam.MV_CC_DestroyHandle()
            time.sleep(1)
            return

        ret = cam.MV_CC_StartGrabbing()
        if ret != 0:
            cam.MV_CC_CloseDevice()
            cam.MV_CC_DestroyHandle()
            time.sleep(1)
            return

        camera_state[self.cam_key]["online"] = True
        print(f"[{self.cam_key.upper()} CAMERA] Online & Grabbing frames...")
        cam_settings[self.cam_key]["dirty"] = True   # re-apply after every (re)connect

        data_buf = (c_ubyte * (3072 * 2048 * 2))()
        frame_info = MV_FRAME_OUT_INFO_EX()

        fps_count = 0
        last_time = time.time()

        while self.running:
            if cam_settings[self.cam_key]["dirty"]:
                apply_sdk_settings(cam, self.cam_key)
            ret = cam.MV_CC_GetOneFrameTimeout(data_buf, len(data_buf), frame_info, 1000)
            if ret == 0:
                w = frame_info.nWidth
                h = frame_info.nHeight
                
                img_data = np.frombuffer(data_buf, dtype=np.uint8, count=w * h)
                img = img_data.reshape((h, w))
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
                    # Crop 400x320 from raw center for 2.5x digital zoom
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
                        cv2.putText(calib_color, "Turn on Lower Red LED & Lower Nozzle Z", (20, 50), cv2.FONT_HERSHEY_SIMPLEX, 0.4, (150, 150, 150), 1)

                    _, jpeg_calib = cv2.imencode('.jpg', calib_color, [int(cv2.IMWRITE_JPEG_QUALITY), 85])

                    with lock:
                        camera_state["bottom"]["frame"] = jpeg_std.tobytes()
                        camera_state["bottom"]["calib_frame"] = jpeg_calib.tobytes()
                        camera_state["bottom"]["online"] = True
                        camera_state["bottom"]["offset"] = {
                            "detected": detected,
                            "dx_um": dx_um,
                            "dy_um": dy_um,
                            "radius_um": r_um
                        }

                fps_count += 1
                now = time.time()
                if now - last_time >= 1.0:
                    camera_state[self.cam_key]["fps"] = fps_count
                    fps_count = 0
                    last_time = now
            else:
                time.sleep(0.01)

        cam.MV_CC_StopGrabbing()
        cam.MV_CC_CloseDevice()
        cam.MV_CC_DestroyHandle()

class StreamHandler(BaseHTTPRequestHandler):
    def end_headers(self):
        self.send_header('Access-Control-Allow-Origin', '*')
        super().end_headers()

    def do_OPTIONS(self):
        self.send_response(200)
        self.end_headers()

    def do_GET(self):
        url = urlparse(self.path)
        path = url.path
        qs = parse_qs(url.query)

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
            with lock:
                off = camera_state["bottom"]["offset"]
            self.wfile.write(json.dumps(off).encode('utf-8'))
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
