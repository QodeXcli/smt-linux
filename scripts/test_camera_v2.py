"""camera_service /api/v2 (plan0201, commits C3 and C4): raw fresh frames, identity, health, dots,
tip; and the calibration sessions (vision_session.py), their records and the session endpoints.

Run both ways - the machine PC has OpenCV 4.x, this repo's own python may have 5.x:
    python3 -I scripts/test_camera_v2.py
    <a python with OpenCV 4.x> -I scripts/test_camera_v2.py

Only the camera SDK is stubbed (MvCameraControl_class); cv2 and numpy are real. The stub is a
fake MVS: ctypes structures shaped like the SDK's, and devices that serve synthetic frames
(scripts/vision_synth.py) with a known truth. camera_service's own CameraWorker runs its real
capture_loop over it, so the publish hook, the serial read and the handle release are the
shipped code, not a copy. The endpoints are called through v2_dispatch and, for the HTTP
plumbing, through StreamHandler with in-memory streams.

The calibration sessions (section 8) are played the way the console page plays them: begin,
then each op of the plan applied to vision_synth.FakeRig - a simulated gantry, Z, R, lamps,
glass plate and nozzle tips, rendered into camera_service's frame slots - with a sample at each
measure op, then finish, into a temporary VCAL_ROOT and evidence archive. Nothing moves: the
rig is numpy.

No socket is opened: socket.socket is replaced before camera_service is imported, and every
attempt to make one is counted and must be zero at the end.
"""
import ctypes
import http.client
import io
import json
import math
import os
import re
import shutil
import socket
import sys
import tempfile
import threading
import time
import types

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, ROOT)
sys.path.insert(0, HERE)

import cv2
import numpy as np

import vision_synth as vs

print("python %s | cv2 %s | numpy %s" % (sys.version.split()[0], cv2.__version__, np.__version__))

fails = []
T_START = time.time()


def check(name, cond, info=""):
    """cond and info may be callables: a check on a response that lacks the key it reads then
    FAILS with the exception as its info, instead of ending the run before the later checks."""
    if callable(cond):
        try:
            cond = bool(cond())
        except Exception as e:
            cond, info = False, "raised %s: %s" % (type(e).__name__, e)
    if callable(info):
        try:
            info = info()
        except Exception as e:
            info = "(info raised %s: %s)" % (type(e).__name__, e)
    print(("PASS  " if cond else "FAIL  ") + name + ("   [" + info + "]" if info else ""))
    if not cond:
        fails.append(name)


# ---------------------------------------------------------------------------------------
# No sockets, at all.
# ---------------------------------------------------------------------------------------
SOCKET_ATTEMPTS = []


def _no_socket(*a, **k):
    SOCKET_ATTEMPTS.append(a)
    raise RuntimeError("this test opens no socket")


socket.socket = _no_socket
socket.create_connection = _no_socket

# ---------------------------------------------------------------------------------------
# A fake MVS SDK. Structure and field names follow the MVS Python samples (the same names
# camera_service reads); only what the service touches is modelled.
# ---------------------------------------------------------------------------------------
MV_GIGE_DEVICE = 0x00000001
MV_USB_DEVICE = 0x00000004
MV_ACCESS_Exclusive = 1
MV_E_NODATA = 0x80000007
MV_E_ACCESS_DENIED = 0x80000203
MONO8, MONO10 = 0x01080001, 0x01080003   # 0x01080003 as the plan's test names it: not Mono8


class MV_GIGE_DEVICE_INFO(ctypes.Structure):
    _fields_ = [("nIpCfgOption", ctypes.c_uint), ("nCurrentIp", ctypes.c_uint),
                ("chManufacturerName", ctypes.c_ubyte * 32), ("chModelName", ctypes.c_ubyte * 32),
                ("chDeviceVersion", ctypes.c_ubyte * 32), ("chManufacturerSpecificInfo", ctypes.c_ubyte * 48),
                ("chSerialNumber", ctypes.c_ubyte * 16), ("chUserDefinedName", ctypes.c_ubyte * 16)]


class MV_USB3_DEVICE_INFO(ctypes.Structure):
    _fields_ = [("CrtlInEndPoint", ctypes.c_ubyte), ("idVendor", ctypes.c_ushort), ("idProduct", ctypes.c_ushort),
                ("chVendorName", ctypes.c_ubyte * 64), ("chModelName", ctypes.c_ubyte * 64),
                ("chFamilyName", ctypes.c_ubyte * 64), ("chDeviceVersion", ctypes.c_ubyte * 64),
                ("chManufacturerName", ctypes.c_ubyte * 64), ("chSerialNumber", ctypes.c_ubyte * 64)]


class _SpecialInfo(ctypes.Union):
    _fields_ = [("stGigEInfo", MV_GIGE_DEVICE_INFO), ("stUsb3VInfo", MV_USB3_DEVICE_INFO)]


class MV_CC_DEVICE_INFO(ctypes.Structure):
    _fields_ = [("nMajorVer", ctypes.c_ushort), ("nMinorVer", ctypes.c_ushort), ("nMacAddrHigh", ctypes.c_uint),
                ("nMacAddrLow", ctypes.c_uint), ("nTLayerType", ctypes.c_uint), ("nReserved", ctypes.c_uint * 4),
                ("SpecialInfo", _SpecialInfo)]


class MV_CC_DEVICE_INFO_LIST(ctypes.Structure):
    _fields_ = [("nDeviceNum", ctypes.c_uint), ("pDeviceInfo", ctypes.POINTER(MV_CC_DEVICE_INFO) * 256)]


class MV_FRAME_OUT_INFO_EX(ctypes.Structure):
    _fields_ = [("nWidth", ctypes.c_ushort), ("nHeight", ctypes.c_ushort), ("enPixelType", ctypes.c_int),
                ("nFrameNum", ctypes.c_uint), ("nDevTimeStampHigh", ctypes.c_uint), ("nDevTimeStampLow", ctypes.c_uint),
                ("nReserved0", ctypes.c_uint), ("nHostTimeStamp", ctypes.c_int64), ("nFrameLen", ctypes.c_uint)]


class FRAME_INFO_WITHOUT_TYPE(ctypes.Structure):
    """An SDK whose frame record lacks enPixelType and nFrameNum: they must read as unknown."""
    _fields_ = [("nWidth", ctypes.c_ushort), ("nHeight", ctypes.c_ushort), ("nHostTimeStamp", ctypes.c_int64),
                ("nFrameLen", ctypes.c_uint)]


class FakeDevice:
    def __init__(self, layer, serial, fps):
        self.layer, self.fps = layer, fps
        self.info = MV_CC_DEVICE_INFO()
        self.info.nTLayerType = layer
        sub = self.info.SpecialInfo.stGigEInfo if layer == MV_GIGE_DEVICE else self.info.SpecialInfo.stUsb3VInfo
        for i, ch in enumerate(serial.encode("ascii")):
            sub.chSerialNumber[i] = ch
        self.frames = []            # uint8 images, served in turn
        self.pixel_type = MONO8
        self.stopped = False        # GetOneFrameTimeout times out (a camera that stopped sending)
        self.raise_once = False     # GetOneFrameTimeout raises once (a fault mid-grab)
        self.open_by = None         # exclusive access: the handle holding it
        self.log = []               # (handle, call, result)
        self.served = 0


DEVICES = []
_HANDLES = [0]


class MvCamera:
    def __init__(self):
        _HANDLES[0] += 1
        self.hid = _HANDLES[0]
        self.dev = None

    @staticmethod
    def MV_CC_EnumDevices(layer, dev_list):
        devs = [d for d in DEVICES if d.layer & layer]
        dev_list.nDeviceNum = len(devs)
        for i, d in enumerate(devs):
            dev_list.pDeviceInfo[i] = ctypes.pointer(d.info)
        return 0

    def MV_CC_CreateHandle(self, info):
        self.dev = next(d for d in DEVICES if d.layer == info.nTLayerType)
        self.dev.log.append((self.hid, "CreateHandle", 0))
        return 0

    def MV_CC_OpenDevice(self, access, key):
        d = self.dev
        ret = MV_E_ACCESS_DENIED if d.open_by is not None else 0
        if ret == 0:
            d.open_by = self.hid
        d.log.append((self.hid, "OpenDevice", ret))
        return ret

    def MV_CC_StartGrabbing(self):
        self.dev.log.append((self.hid, "StartGrabbing", 0))
        return 0

    def MV_CC_GetOneFrameTimeout(self, buf, size, info, msec):
        d = self.dev
        if d.raise_once:
            d.raise_once = False
            raise RuntimeError("fake SDK fault in the middle of a grab")
        frames = d.frames
        if d.stopped or not frames:
            time.sleep(0.05)
            return MV_E_NODATA
        time.sleep(1.0 / d.fps)
        img = frames[d.served % len(frames)]
        d.served += 1
        ctypes.memmove(buf, img.ctypes.data, img.size)
        h, w = img.shape
        fields = {"nWidth": w, "nHeight": h, "enPixelType": d.pixel_type, "nFrameNum": d.served,
                  "nHostTimeStamp": int(time.time() * 1000), "nFrameLen": img.size}
        for name, val in fields.items():
            if hasattr(type(info), name):
                setattr(info, name, val)
        return 0

    def MV_CC_StopGrabbing(self):
        self.dev.log.append((self.hid, "StopGrabbing", 0))
        return 0

    def MV_CC_CloseDevice(self):
        if self.dev.open_by == self.hid:
            self.dev.open_by = None
        self.dev.log.append((self.hid, "CloseDevice", 0))
        return 0

    def MV_CC_DestroyHandle(self):
        self.dev.log.append((self.hid, "DestroyHandle", 0))
        return 0

    def MV_CC_SetEnumValue(self, key, val):
        return 0

    def MV_CC_SetFloatValue(self, key, val):
        return 0


sdk = types.ModuleType("MvCameraControl_class")
for name, val in (("MvCamera", MvCamera), ("MV_CC_DEVICE_INFO_LIST", MV_CC_DEVICE_INFO_LIST),
                  ("MV_CC_DEVICE_INFO", MV_CC_DEVICE_INFO), ("MV_FRAME_OUT_INFO_EX", MV_FRAME_OUT_INFO_EX),
                  ("MV_ACCESS_Exclusive", MV_ACCESS_Exclusive), ("MV_GIGE_DEVICE", MV_GIGE_DEVICE),
                  ("MV_USB_DEVICE", MV_USB_DEVICE), ("cast", ctypes.cast), ("POINTER", ctypes.POINTER),
                  ("c_ubyte", ctypes.c_ubyte)):
    setattr(sdk, name, val)
sys.modules["MvCameraControl_class"] = sdk

import camera_service as cs   # noqa: E402  (after the stubs, deliberately)

VCAL = tempfile.mkdtemp(prefix="vcal-")
cs.VCAL_ROOT = VCAL
check("camera_service imported vision_core", cs.vcore is not None, str(cs.VCORE_ERROR))

# ---------------------------------------------------------------------------------------
# Synthetic scenes with a known truth.
# ---------------------------------------------------------------------------------------
TW, TH = 3072, 2048
BW, BH = 1280, 1024
C_TOP = np.array([(TW - 1) / 2.0, (TH - 1) / 2.0])
C_BOT = np.array([(BW - 1) / 2.0, (BH - 1) / 2.0])

J_B = (1000.0 / 29.2) * vs.rot(178.6) @ np.diag([1.0, -1.0])     # bottom: 29.2 um/px, mirrored
TIP_REF = C_BOT + np.array([12.3, -7.7])
TIP_MM = np.array([0.0213, -0.0377])
TIP_TRUTH = TIP_REF + J_B @ TIP_MM


def tip_frame(seed, shift_px=(0.0, 0.0)):
    cm = TIP_MM + np.linalg.solve(J_B, np.asarray(shift_px, dtype=float))
    return vs.render_scene(BW, BH, J_B, TIP_REF, vs.tip_shapes(cm, bore=0.15, level=180.0), bg=30.0, noise=3.0,
                           blur=0.8, seed=seed)


t = time.time()
BOTTOM_FRAMES = [tip_frame(s) for s in (11, 12, 13, 14)]
M_TOP = vs.cam_matrix(16.0, 0.7)
TOP_FRAMES, DOT_PX = [], None
for s in (21, 22):
    img, _ij, px = vs.render_dots(TW, TH, M_TOP, (0.237, -0.411), k1=2e-3, seed=s)
    TOP_FRAMES.append(img)
    DOT_PX = px
print("      (scenes rendered in %.1f s)" % (time.time() - t))

dev_top = FakeDevice(MV_GIGE_DEVICE, "DA6699970", fps=12)
dev_bot = FakeDevice(MV_USB_DEVICE, "DA5607758", fps=30)
dev_top.frames = TOP_FRAMES
dev_bot.frames = BOTTOM_FRAMES
DEVICES.extend([dev_top, dev_bot])


SEEN_REASONS = set()    # every reason id answered during this run: each must be in cs.V2_REASONS


def get(path, **q):
    status, obj = cs.v2_dispatch("GET", path, {k: [str(v)] for k, v in q.items()}, {}, b"")
    if obj.get("reason"):
        SEEN_REASONS.add(obj["reason"])
    return status, obj


def wait_until(cond, timeout, step=0.02):
    t_end = time.time() + timeout
    while time.time() < t_end:
        if cond():
            return True
        time.sleep(step)
    return cond()


def wait_frames(cam, k, timeout=5.0):
    s0 = cs.frame_slots[cam].seq
    return wait_until(lambda: cs.frame_slots[cam].seq >= s0 + k, timeout)


# ---------------------------------------------------------------------------------------
# 1. FrameSlot on its own: freshness, copies only while waited on, per-frame timeout.
# ---------------------------------------------------------------------------------------
class Counted:
    copies = 0

    def __init__(self, k):
        self.k = k

    def copy(self):
        Counted.copies += 1
        return Counted(self.k)


def producer(slot, rate, stop):
    k = 0
    while not stop[0]:
        time.sleep(1.0 / rate)
        k += 1
        slot.publish(Counted(k), {"frame_num": k})


slot = cs.FrameSlot()
stop = [False]
th = threading.Thread(target=producer, args=(slot, 30, stop), daemon=True)
th.start()
time.sleep(0.3)
check("FrameSlot: nothing is copied while nobody waits", Counted.copies == 0 and slot.seq >= 5,
      "%d copies over %d frames" % (Counted.copies, slot.seq))
s0 = slot.seq
got = slot.fresh(n=3, skip=1)
seqs = [f[0] for f in got] if got else []
check("FrameSlot: fresh(3, skip=1) returns 3 frames with seq >= request + 2, in order",
      len(seqs) == 3 and min(seqs) >= s0 + 2 and seqs == sorted(seqs), "requested at %d, got %s" % (s0, seqs))
check("FrameSlot: each frame carries seq, publish time and its meta",
      got is not None and all(f[2]["seq"] == f[0] and "t" in f[2] and f[2]["frame_num"] == f[1].k for f in got))
check("FrameSlot: the held frames are dropped once nobody waits", slot.frames == [] and slot.want == 0)
stop[0] = True
th.join()

slow = cs.FrameSlot()
stop2 = [False]
th2 = threading.Thread(target=producer, args=(slow, 2.5, stop2), daemon=True)
th2.start()
t = time.time()
got2 = slow.fresh(n=3, skip=1, timeout=0.7)
dt = time.time() - t
check("FrameSlot: the timeout is per frame - a 2.5 fps camera still delivers 3 frames under a 0.7 s timeout",
      got2 is not None and len(got2) == 3 and dt > 1.0, "%.2f s, %s" % (dt, None if got2 is None else [f[0] for f in got2]))
stop2[0] = True
th2.join()
t = time.time()
none = slow.fresh(n=1, timeout=0.5)
dt = time.time() - t
check("FrameSlot: a stopped producer gives None after the timeout", none is None and 0.45 < dt < 0.8, "%.2f s" % dt)


class NoCopy(np.ndarray):
    """A frame whose copy fails, as a 6 MB copy can (MemoryError)."""
    def copy(self, *a, **k):
        raise MemoryError("Unable to allocate 6.00 MiB for an array")


def grab_like(slot, img, stop):
    """What grab_frames does around the hook: publish, and record (never raise) a fault."""
    while not stop[0]:
        try:
            slot.publish(img, {"frame_num": 1})
        except Exception as e:
            slot.fault = "%s: %s" % (type(e).__name__, e)
        time.sleep(1.0 / 30)


bad = cs.FrameSlot()
stop5 = [False]
th5 = threading.Thread(target=grab_like, args=(bad, np.zeros((64, 64), np.uint8).view(NoCopy), stop5), daemon=True)
th5.start()
time.sleep(0.1)
s_bad = bad.seq
out5 = {}


def wait5():
    t0 = time.time()
    out5["got"] = bad.fresh(n=1, skip=1, timeout=0.3)
    out5["dt"] = time.time() - t0


w5 = threading.Thread(target=wait5, daemon=True)     # in a thread: a regression is a FAIL, not a hung test
w5.start()
w5.join(2.0)
s_bad2 = bad.seq
check("FrameSlot: frames whose copy fails are no frames - None after the timeout while the camera keeps sending",
      lambda: not w5.is_alive() and out5["got"] is None and out5["dt"] < 1.0 and s_bad2 >= s_bad + 5
      and "MemoryError" in str(bad.fault) and bad.want == 0,
      lambda: "%s, %d frames arrived meanwhile, fault %s" % (
          "still waiting after 2 s" if w5.is_alive() else "%.2f s" % out5["dt"], s_bad2 - s_bad, bad.fault))
stop5[0] = True
th5.join()
w5.join(1.0)
stop6 = [False]
th6 = threading.Thread(target=grab_like, args=(bad, np.zeros((64, 64), np.uint8), stop6), daemon=True)
th6.start()
got6 = bad.fresh(n=2, skip=1, timeout=0.5)
stop6[0] = True
th6.join()
check("FrameSlot: once copies succeed again the same slot delivers", got6 is not None and len(got6) == 2)

# ---------------------------------------------------------------------------------------
# 2. Frame metadata and the device serial, read defensively.
# ---------------------------------------------------------------------------------------
NS = types.SimpleNamespace
m = cs._frame_meta(NS(nFrameNum=7, nHostTimeStamp=123, enPixelType=MONO8, nFrameLen=100), 10, 10, "bottom")
check("_frame_meta: Mono8 by pixel type, frame number and host time read",
      m["mono8"] is True and m["frame_num"] == 7 and m["host_ts"] == 123 and (m["w"], m["h"]) == (10, 10))
check("_frame_meta: another pixel type is not Mono8",
      cs._frame_meta(NS(enPixelType=MONO10, nFrameLen=100), 10, 10, "bottom")["mono8"] is False)
check("_frame_meta: no pixel type -> Mono8 decided by the frame length",
      cs._frame_meta(NS(nFrameLen=100), 10, 10, "bottom")["mono8"] is True
      and cs._frame_meta(NS(nFrameLen=200), 10, 10, "bottom")["mono8"] is False)


class Hostile:
    @property
    def nFrameNum(self):
        raise OSError("field read failed")

    @property
    def enPixelType(self):
        raise AttributeError("no such field")


mh = cs._frame_meta(Hostile(), 10, 10, "bottom")
check("_frame_meta: missing or failing fields are None (unknown), never an exception",
      mh["frame_num"] is None and mh["pixel_type"] is None and mh["mono8"] is None and mh["w"] == 10)

check("_dev_serial: GigE and USB3 serials read up to the NUL",
      cs._dev_serial(dev_top.info, MV_GIGE_DEVICE) == "DA6699970" and cs._dev_serial(dev_bot.info, MV_USB_DEVICE) == "DA5607758")
check("_dev_serial: a char-array serial (bytes) is read too",
      cs._dev_serial(NS(SpecialInfo=NS(stUsb3VInfo=NS(chSerialNumber=b"DA123\x00junk"))), MV_USB_DEVICE) == "DA123")
check("_dev_serial: no record, or an empty serial, is None",
      cs._dev_serial(object(), MV_USB_DEVICE) is None and cs._dev_serial(MV_CC_DEVICE_INFO(), MV_GIGE_DEVICE) is None)

# ---------------------------------------------------------------------------------------
# 3. The real grab loop over the fake SDK.
# ---------------------------------------------------------------------------------------
w_top = cs.CameraWorker(MV_GIGE_DEVICE, "top", 0)
w_bot = cs.CameraWorker(MV_USB_DEVICE, "bottom", 0)
w_top.start()
w_bot.start()
ready = wait_until(lambda: cs.frame_slots["top"].seq >= 3 and cs.frame_slots["bottom"].seq >= 10, 15.0)
check("both workers grab through the fake SDK", ready,
      "top seq %d, bottom seq %d" % (cs.frame_slots["top"].seq, cs.frame_slots["bottom"].seq))
time.sleep(1.1)   # one fps period

st, hb = get("/api/v2/health", cam="bottom")
st2, ht = get("/api/v2/health", cam="top")
check("health bottom: ok, online, fresh, Mono8, 1280x1024",
      st == 200 and hb["ok"] and hb["online"] and not hb["stale"] and hb["mono8"] is True
      and hb["pixel_format"] == "Mono8" and (hb["w"], hb["h"]) == (BW, BH) and hb["age_ms"] < 500, json.dumps(hb)[:300])
check("health: the serial read at open, matching the documented ones",
      hb["serial"] == "DA5607758" and hb["expected_serial"] == "DA5607758" and hb["serial_matches_doc"] is True
      and ht["serial"] == "DA6699970" and ht["serial_matches_doc"] is True, "%s / %s" % (hb["serial"], ht["serial"]))
check("health: seq, frame number, fps and model reported",
      hb["seq"] > 0 and hb["frame_num"] and hb["fps"] > 0 and hb["model"] == "MV-CU013-A0UM"
      and ht["ok"] and (ht["w"], ht["h"]) == (TW, TH), "fps %s, frame_num %s" % (hb["fps"], hb["frame_num"]))
check("health: an unknown camera is a 400", get("/api/v2/health", cam="side")[0] == 400)

# --- tip -------------------------------------------------------------------------------
s0 = cs.frame_slots["bottom"].seq
near = TIP_TRUTH + np.array([3.0, -2.0])
st, r = get("/api/v2/tip", cam="bottom", near="%.2f,%.2f" % (near[0], near[1]), search_px=40)
e = math.hypot(r.get("u", 99) - TIP_TRUTH[0], r.get("v", 99) - TIP_TRUTH[1]) if r.get("ok") else 99.0
check("tip: the expected u/v within 0.05 px (raw full-resolution pixels)", st == 200 and r["ok"] and e < 0.05,
      "error %.4f px, spread %s px, r %.2f px" % (e, r.get("spread_px"), r.get("r_px", 0)))
check("tip: 3 frames, every one with seq >= request + 2, and its age",
      r.get("frames") == 3 and min(r.get("seqs", [0])) >= s0 + 2 and r.get("seq") == max(r.get("seqs", [0]))
      and r.get("age_ms") is not None and r["age_ms"] < 1000 and r.get("image") == {"w": BW, "h": BH},
      "requested at %d, seqs %s, age %s ms" % (s0, r.get("seqs"), r.get("age_ms")))
check("tip: names the camera its frames came from (serial read at open) and their device frame number",
      r.get("serial") == "DA5607758" and isinstance(r.get("frame_num"), int) and r["frame_num"] > 0,
      "serial %s, frame_num %s" % (r.get("serial"), r.get("frame_num")))
st, r0 = get("/api/v2/tip")
e0 = math.hypot(r0.get("u", 99) - TIP_TRUTH[0], r0.get("v", 99) - TIP_TRUTH[1]) if r0.get("ok") else 99.0
check("tip: with no near/search the whole frame is searched", st == 200 and r0["ok"] and e0 < 0.05, "%.4f px" % e0)
check("tip: a malformed near is a 400, not a guess",
      get("/api/v2/tip", near="1,nan")[0] == 400 and get("/api/v2/tip", near="5")[0] == 400
      and get("/api/v2/tip", frames=9)[0] == 400)
check("frames below the settle count (3 bottom, 2 top) is a 400: one frame has no spread to check",
      get("/api/v2/tip", frames=1)[0] == 400 and get("/api/v2/tip", frames=2)[0] == 400
      and get("/api/v2/dots", cam="top", pitch_mm="1.0", frames=1)[0] == 400
      and get("/api/v2/tip", frames=1)[1]["detail"]["param"] == "frames")

# --- dots ------------------------------------------------------------------------------
s0 = cs.frame_slots["top"].seq
st, d = get("/api/v2/dots", cam="top", pitch_mm="1.0")
if d.get("ok"):
    cu = np.array([d["centre_dot"]["u"], d["centre_dot"]["v"]])
    ed = float(np.sqrt(((DOT_PX - cu) ** 2).sum(axis=1)).min())
    near_c = float(np.sqrt(((DOT_PX - C_TOP) ** 2).sum(axis=1)).min())
else:
    ed, near_c = 99.0, 0.0
check("dots: the centre dot's u/v within 0.05 px of the rendered one", st == 200 and d["ok"] and ed < 0.05,
      "error %.4f px; %s dots, spread %s px" % (ed, d.get("n"), d.get("spread_px")))
check("dots: it is the dot nearest the image centre",
      d.get("ok") and abs(math.hypot(*(cu - C_TOP)) - near_c) < 0.1, "%.2f px from the centre" % math.hypot(*(cu - C_TOP)))
check("dots: fit summary - 16.00 um/px, cubic, rms < 1 um, plate angle 0.7 deg",
      d.get("ok") and abs(d["um_per_px"] / 16.0 - 1.0) < 1e-3 and d["deg"] == 3 and d["rms_um"] < 1.0
      and abs(d["rot_deg"] - 0.7) < 0.05 and d["n"] > 1000 and d["polarity"] == "bright",
      "%.5f um/px, deg %s, rms %.3f um, rot %.3f" % (d.get("um_per_px", 0), d.get("deg"), d.get("rms_um", 0), d.get("rot_deg", 0)))
check("dots: 2 frames (top camera), both exposed after the request",
      d.get("frames") == 2 and min(d.get("seqs", [0])) >= s0 + 2, "requested at %d, seqs %s" % (s0, d.get("seqs")))
check("dots: pitch_mm is required", get("/api/v2/dots", cam="top")[0] == 400)
blank = np.full((BH, BW), 30, dtype=np.uint8)
check("dots: an image with no plate is too_few_dots", cs._dots_one(blank, 1.0)["reason"] == "too_few_dots")
rng = np.random.default_rng(1)
noise = rng.integers(0, 255, (TH, TW), dtype=np.uint8)
scattered = np.full((TH, TW), 30, np.uint8)
for u, v in rng.uniform(50, [TW - 50, TH - 50], size=(300, 2)):
    cv2.circle(scattered, (int(u), int(v)), 6, 200, -1, lineType=cv2.LINE_AA)
rn_, rsc = cs._dots_one(noise, 1.0), cs._dots_one(scattered, 1.0)
check("dots: sensor noise and 300 scattered dots are no_lattice, never ok - a third of random blobs index onto some grid",
      lambda: rn_.get("reason") == "no_lattice" and rsc.get("reason") == "no_lattice"
      and rn_["detail"]["rms_um"] > rn_["detail"]["lim_um"] == 100.0,
      lambda: "noise %s / scattered %s" % (rn_.get("detail") or rn_.get("ok"), rsc.get("detail") or rsc.get("ok")))

# --- the operator's contrast and brightness never reach a measurement -------------------
dev_bot.frames = [BOTTOM_FRAMES[0]]
wait_frames("bottom", 4)
st, ra = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
with cs.lock:
    pre_a = cs.camera_state["bottom"]["gray"].copy()
cs.cam_settings["bottom"]["contrast"], cs.cam_settings["bottom"]["brightness"] = 3.0, -50
wait_frames("bottom", 4)
st2, rb = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
with cs.lock:
    pre_b = cs.camera_state["bottom"]["gray"].copy()
cs.cam_settings["bottom"]["contrast"], cs.cam_settings["bottom"]["brightness"] = 1.0, 0
same = ra.get("ok") and rb.get("ok") and all(ra[k] == rb[k] for k in ("u", "v", "r_px", "sharpness", "edge_rms_px"))
check("contrast 3 / brightness -50: the preview changes, the v2 result does not (raw frame)",
      same and float(np.abs(pre_a.astype(float) - pre_b.astype(float)).mean()) > 5.0,
      "u %.6f vs %.6f; preview mean %.1f -> %.1f" % (ra.get("u", 0), rb.get("u", 0), pre_a.mean(), pre_b.mean()))
dev_bot.frames = BOTTOM_FRAMES

# --- pixel format -----------------------------------------------------------------------
dev_bot.pixel_type = MONO10
wait_until(lambda: cs.frame_slots["bottom"].snapshot()[2].get("pixel_type") == MONO10, 3.0)
st, rp = get("/api/v2/tip")
st_h, hp = get("/api/v2/health", cam="bottom")
check("pixel type 0x01080003 -> 409 pixel_format, naming the format",
      st == 409 and rp["reason"] == "pixel_format" and rp["detail"]["fmt"] == "0x01080003", json.dumps(rp))
check("health reports it too: mono8 false, not ok",
      not hp["ok"] and hp["reason"] == "pixel_format" and hp["mono8"] is False, "%s %s" % (hp["reason"], hp["mono8"]))
dev_bot.pixel_type = MONO8
wait_until(lambda: cs.frame_slots["bottom"].snapshot()[2].get("pixel_type") == MONO8, 3.0)

# --- identity against a stored calibration record ---------------------------------------
RID = "bottom_map-0123456789abcdef"


def store(rec, active=None):
    os.makedirs(os.path.join(VCAL, "records"), exist_ok=True)
    with open(os.path.join(VCAL, "records", RID + ".json"), "w", encoding="utf-8") as f:
        json.dump(rec, f)
    with open(os.path.join(VCAL, "active.json"), "w", encoding="utf-8") as f:
        f.write(json.dumps({"bottom_map": RID}) if active is None else active)


store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": "DA0000001"}, "image": {"w": BW, "h": BH}})
st, rc = get("/api/v2/tip")
_, hc = get("/api/v2/health", cam="bottom")
_, htc = get("/api/v2/health", cam="top")
check("a serial that differs from the stored record -> 409 camera_changed",
      st == 409 and rc["reason"] == "camera_changed" and rc["detail"]["serial"] == "DA5607758"
      and rc["detail"]["cal_serial"] == "DA0000001" and rc["detail"]["record"] == RID, json.dumps(rc))
check("health says camera_changed for that camera only",
      hc["reason"] == "camera_changed" and not hc["ok"] and htc["ok"], "%s / top %s" % (hc["reason"], htc["reason"]))
store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": "DA5607758"}, "image": {"w": 640, "h": 512}})
st, rs = get("/api/v2/tip")
check("the right camera at another image size -> 409 image_size_changed",
      st == 409 and rs["reason"] == "image_size_changed" and (rs["detail"]["cw"], rs["detail"]["ch"]) == (640, 512)
      and (rs["detail"]["w"], rs["detail"]["h"]) == (BW, BH), json.dumps(rs))
store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": "DA5607758"}, "image": {"w": BW, "h": BH}})
st, rm = get("/api/v2/tip")
_, hm = get("/api/v2/health", cam="bottom")
check("the right camera at the right size measures, and health names the record checked",
      st == 200 and rm["ok"] and hm["ok"] and hm["calibration"] == {"records": [RID], "serial_checked": True},
      json.dumps(hm["calibration"]))
store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": None}, "image": {"w": BW, "h": BH}})
_, hn = get("/api/v2/health", cam="bottom")
check("a record made without a readable serial is held to its size only, and says so",
      lambda: hn["ok"] and hn["calibration"]["serial_checked"] is False, lambda: json.dumps(hn["calibration"]))
store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": "DA5607758"}})
st, ri = get("/api/v2/tip")
check("a record of this camera with no image size is refused as unreadable, naming itself - not as a size change",
      lambda: st == 500 and ri["reason"] == "internal_error" and RID in ri["detail"]["error"]
      and "no image size" in ri["detail"]["error"], lambda: json.dumps(ri)[:200])
store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": "DA5607758"}, "image": {"w": "1280", "h": BH}})
check("an image size that is not a whole number is unreadable too", get("/api/v2/tip")[0] == 500)
store({}, active="{not json")
st, rx = get("/api/v2/tip")
check("an unreadable active.json refuses (500), never passes as 'no calibration'",
      st == 500 and rx["reason"] == "internal_error" and not rx["ok"], json.dumps(rx)[:160])
store({}, active=json.dumps({"bottom_map": "../../etc/passwd"}))
check("a pointer that is not a record id refuses", get("/api/v2/tip")[0] == 500)
check("a record id with a trailing newline is not a record id", cs._RECORD_ID.match(RID + "\n") is None
      and cs._RECORD_ID.match(RID) is not None)
shutil.rmtree(VCAL)
os.makedirs(VCAL)
check("no store at all: nothing to check against, the measurement runs", get("/api/v2/tip")[1].get("ok") is True)

# --- not settled ------------------------------------------------------------------------
shifted = tip_frame(15, shift_px=(0.5, 0.0))
dev_bot.frames = [BOTTOM_FRAMES[0], shifted]
wait_frames("bottom", 3)
t = time.time()
st, rn = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
dt = time.time() - t
check("a tip jumping 0.5 px between frames -> not_settled after 2.5 s of retries (status 200, ok false)",
      lambda: st == 200 and rn["reason"] == "not_settled" and 2.5 <= dt < 4.5 and rn["detail"]["t"] >= 2.5
      and 0.4 < rn["detail"]["spread"] < 0.6, lambda: "%.2f s, %s" % (dt, json.dumps(rn)[:200]))
check("... and says what moved: the same sharp circle in every frame -> cause moving, three frames listed, the radius steady",
      lambda: rn["detail"].get("cause") == "moving" and len(rn["detail"]["frames"]) == 3 and rn["detail"]["dr_rel"] < 0.02
      and all(abs(f["r_px"] - rn["detail"]["frames"][0]["r_px"]) < 0.5 for f in rn["detail"]["frames"]), lambda: json.dumps(rn)[:400])
# The detector changing its mind is not a vibration: frames that alternate between a disc and a smaller one beside it.
cm_odd = TIP_MM + np.linalg.solve(J_B, np.array([5.0, 0.0]))
odd_frame = vs.render_scene(BW, BH, J_B, TIP_REF, vs.tip_shapes(cm_odd, od=0.20, bore=0.06, level=180.0), bg=30.0, noise=3.0, blur=0.8, seed=15)
dev_bot.frames = [BOTTOM_FRAMES[0], odd_frame]
wait_frames("bottom", 3)
st, rcn = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
check("frames that alternate between two different circles -> not_settled with cause candidate, the radii of the frames in the answer"
      " (the old text called this a vibration)",
      lambda: st == 200 and rcn["reason"] == "not_settled" and rcn["detail"].get("cause") == "candidate" and rcn["detail"]["dr_rel"] > 0.3
      and len(rcn["detail"]["frames"]) == 3 and len({round(f["r_px"]) for f in rcn["detail"]["frames"]}) >= 2,
      lambda: json.dumps(rcn)[:500])
dev_bot.frames = BOTTOM_FRAMES

# --- camera_stale ----------------------------------------------------------------------
dev_bot.stopped = True
s_stop = cs.frame_slots["bottom"].seq
time.sleep(0.25)
check("(the fake camera has stopped)", cs.frame_slots["bottom"].seq <= s_stop + 1)
t = time.time()
st, rst = get("/api/v2/tip")
dt = time.time() - t
check("producer stopped -> 503 camera_stale within 1.6 s", st == 503 and rst["reason"] == "camera_stale" and dt <= 1.6,
      "%.2f s, %s" % (dt, json.dumps(rst)))
check("camera_stale names the camera and the frame age (s)",
      lambda: rst["detail"]["cam"] == "bottom" and rst["detail"]["age"] >= 1.5, lambda: json.dumps(rst)[:200])
_, hs = get("/api/v2/health", cam="bottom")
check("health: stale, not ok, although the worker still says online",
      hs["stale"] and not hs["ok"] and hs["reason"] == "camera_stale" and hs["online"], json.dumps(hs)[:200])
nc = cs.nozzle_center_payload()
check("nozzle-center: age_ms shows the old offset for what it is",
      lambda: nc["age_ms"] is not None and nc["age_ms"] > 1500, lambda: json.dumps(nc))
dev_bot.stopped = False
wait_frames("bottom", 5)

# --- nozzle-center ----------------------------------------------------------------------
nc = cs.nozzle_center_payload()
check("nozzle-center carries age_ms and online, beside its old fields",
      lambda: nc["age_ms"] is not None and nc["age_ms"] < 500 and nc["online"] is True
      and {"detected", "dx_um", "dy_um", "radius_um"} <= set(nc), lambda: json.dumps(nc))
# The live overlay's own check (fixed threshold 45) does not see the fake camera's lit tip on a dark field; the core detector, given
# the same crop, does - and says so beside it, DISPLAY ONLY (tip_seen). The legacy answer, which autoCenterAi jogs by, is untouched.
tw = time.time()
while (nc.get("tip_seen") is None) and time.time() - tw < 3.0:
    time.sleep(0.1)
    nc = cs.nozzle_center_payload()
check("nozzle-center: the legacy overlay still reports no tip (a lit tip on a dark field is beyond its threshold of 45), offset 0 / 0,"
      " and tip_seen says the core detector DOES see it, with a radius and a centre offset in crop px",
      lambda: nc["detected"] is False and nc["dx_um"] == 0.0 and nc["dy_um"] == 0.0 and nc["radius_um"] == 0.0
      and nc["tip_seen"]["found"] is True and 5.0 < nc["tip_seen"]["r_px"] < 120.0
      and abs(nc["tip_seen"]["dx_px"]) < 100.0 and abs(nc["tip_seen"]["dy_px"]) < 100.0, lambda: json.dumps(nc))
crop_empty = np.full((320, 400), 40, np.uint8)
ts_empty = cs._tip_seen(crop_empty)
check("_tip_seen on a crop with nothing in it says why (flat); on a saturated crop, saturated; the overlay's second line says so, ASCII only",
      lambda: ts_empty == {"found": False, "why": "flat"} and cs._tip_seen(np.full((320, 400), 255, np.uint8)) == {"found": False, "why": "saturated"}
      and cs._tip_hint(ts_empty) == "No tip found: flat" and cs._tip_hint({"found": True, "r_px": 58.7}).startswith("Tip IS in view (r 59 px)")
      and cs._tip_hint(None) == "Turn on Lower Red LED & Lower Nozzle Z" and all(ord(c) < 128 for c in cs._tip_hint(ts_empty) + cs._tip_hint({"found": True, "r_px": 3})),
      lambda: json.dumps(ts_empty))

# --- the publish hook cannot take the preview down --------------------------------------
def broken_publish(img, meta):
    raise MemoryError("no room for a copy")


cs.frame_slots["bottom"].publish = broken_publish
time.sleep(0.1)     # a publish already under way when it was swapped has finished
with cs.lock:
    jpeg0 = cs.camera_state["bottom"]["frame"]
seq_before = cs.frame_slots["bottom"].seq
time.sleep(0.4)
with cs.lock:
    jpeg1 = cs.camera_state["bottom"]["frame"]
_, hf = get("/api/v2/health", cam="bottom")
del cs.frame_slots["bottom"].publish
check("a failing publish is recorded, and the preview keeps running",
      jpeg1 is not jpeg0 and cs.frame_slots["bottom"].seq == seq_before and "MemoryError" in str(hf["hook_fault"])
      and cs.camera_state["bottom"]["online"], str(hf["hook_fault"]))
cs.frame_slots["bottom"].fault = None
wait_frames("bottom", 3)


# ---------------------------------------------------------------------------------------
# 4. HTTP plumbing, through the real handler with in-memory streams.
# ---------------------------------------------------------------------------------------
def request(method, path, headers=None, body=b""):
    h = cs.StreamHandler.__new__(cs.StreamHandler)
    raw = "".join("%s: %s\r\n" % kv for kv in (headers or {}).items())
    if body:
        raw += "Content-Length: %d\r\n" % len(body)
    h.headers = http.client.parse_headers(io.BytesIO(raw.encode("latin-1") + b"\r\n"))
    h.rfile, h.wfile = io.BytesIO(body), io.BytesIO()
    h.path, h.command, h.request_version = path, method, "HTTP/1.1"
    h.requestline = "%s %s HTTP/1.1" % (method, path)
    h.client_address = ("127.0.0.1", 0)
    h.close_connection = True
    h.log_message = lambda *a: None
    getattr(h, "do_" + method)()
    head, _, payload = h.wfile.getvalue().partition(b"\r\n\r\n")
    try:
        reason = json.loads(payload).get("reason")
    except Exception:
        reason = None
    if reason:
        SEEN_REASONS.add(reason)
    lines = head.decode("latin-1").split("\r\n")
    hdrs = {}
    for line in lines[1:]:
        k, _, v = line.partition(": ")
        hdrs[k.lower()] = v
    return int(lines[0].split()[1]), hdrs, payload


st, hd, body = request("GET", "/api/v2/health?cam=bottom")
check("GET /api/v2/health through the handler: 200 JSON, Cache-Control no-store, CORS *",
      st == 200 and hd.get("cache-control") == "no-store" and hd.get("content-type", "").startswith("application/json")
      and hd.get("access-control-allow-origin") == "*" and json.loads(body)["ok"] is True, str(hd))
st, hd, body = request("GET", "/api/v2/no-such-thing")
check("an unknown v2 path: 404 not_found, still no-store",
      st == 404 and json.loads(body)["reason"] == "not_found" and hd.get("cache-control") == "no-store")
st, hd, _ = request("OPTIONS", "/api/v2/session/begin")
check("OPTIONS preflight allows GET, POST, OPTIONS and the Content-Type header",
      st == 200 and hd.get("access-control-allow-methods") == "GET, POST, OPTIONS"
      and hd.get("access-control-allow-headers") == "Content-Type", str(hd))
st, hd, body = request("POST", "/api/v2/session/begin", {"Origin": "http://evil.example", "Content-Type": "application/json"},
                       b'{"kind": "plate"}')
check("POST from http://evil.example: 403 origin_refused",
      st == 403 and json.loads(body)["reason"] == "origin_refused" and hd.get("cache-control") == "no-store", body.decode())
st, hd, body = request("POST", "/api/v2/session/begin", {"Origin": "http://localhost:8080", "Content-Type": "application/json"},
                       b'{"kind": "plate"}')
check("POST from http://localhost:8080 passes the Origin check and reaches the route (no status: 400 bad_request,"
      " and no session is opened)",
      st == 400 and json.loads(body)["reason"] == "bad_request" and json.loads(body)["detail"].get("param") == "status"
      and cs._session is None, body.decode())
st, hd, body = request("POST", "/api/v2/session/begin", {"Content-Type": "application/json"}, b"{not json")
check("POST with no Origin passes the check and reaches the body (bad JSON: 400 bad_json)",
      st == 400 and json.loads(body)["reason"] == "bad_json", body.decode())
st, hd, body = request("POST", "/api/v2/session/begin", {"Origin": "http://localhost:8080",
                                                        "Content-Length": str(cs.V2_MAX_BODY + 1)})
check("POST with a body over 1 MiB: 413, refused before it is read, still no-store",
      st == 413 and json.loads(body)["reason"] == "bad_request" and hd.get("cache-control") == "no-store", body.decode())
st, _, _ = request("POST", "/api/evidence/capture")
check("POST outside /api/v2 is still 501, as before do_POST existed", st == 501)
st, hd, body = request("GET", "/api/vision/nozzle-center")
nb = json.loads(body)
check("GET /api/vision/nozzle-center through the handler carries age_ms and online",
      st == 200 and "age_ms" in nb and nb["online"] is True and "dx_um" in nb, body.decode())
st, hd, body = request("GET", "/status")
sb = json.loads(body)
check("GET /status is unchanged",
      st == 200 and set(sb) == {"top", "bottom"} and set(sb["top"]) == {"online", "fps", "light", "model"}
      and set(sb["bottom"]) == {"online", "fps", "light", "model", "offset"}, str(sorted(sb["bottom"])))

# The Origin rule itself, through v2_dispatch.
cases = [("http://evil.example", True), ("http://localhost:8080", False), ("http://localhost:8085", False),
         ("http://127.0.0.1:8080", False), ("http://127.0.0.1:8085", False), (None, False),
         ("http://localhost:8080.evil.example", True), ("null", True), ("http://localhost", True),
         ("https://localhost:8080", True)]
wrong = []
for origin, refused in cases:
    hdrs = {} if origin is None else {"Origin": origin}
    status, obj = cs.v2_dispatch("POST", "/api/v2/session/begin", {}, hdrs, b"{}")
    SEEN_REASONS.add(obj["reason"])
    if (status == 403 and obj["reason"] == "origin_refused") != refused:
        wrong.append((origin, status))
status, obj = cs.v2_dispatch("POST", "/api/v2/session/begin", {}, {"origin": "http://evil.example"}, b"{}")
check("the Origin rule: only localhost / 127.0.0.1 on 8080 and 8085, or no Origin",
      not wrong and status == 403, "wrong: %s" % wrong)

# ---------------------------------------------------------------------------------------
# 5. An exception mid-grab releases the camera, and the worker gets it back.
#    (Last: it also switches the SDK's frame record to one without enPixelType/nFrameNum.)
# ---------------------------------------------------------------------------------------
cs.MV_FRAME_OUT_INFO_EX = FRAME_INFO_WITHOUT_TYPE
h_before = dev_bot.open_by
n_log = len(dev_bot.log)
dev_bot.raise_once = True
back = wait_until(lambda: dev_bot.open_by not in (None, h_before) and cs.frame_slots["bottom"].snapshot()[2].get("pixel_type") is None
                  and cs.camera_state["bottom"]["online"], 8.0)
calls = [(hid, call, ret) for hid, call, ret in dev_bot.log[n_log:]]
released = [c for hid, c, _ in calls if hid == h_before]
reopen = [(c, ret) for hid, c, ret in calls if hid != h_before and c == "OpenDevice"]
check("an exception mid-grab stops, closes and destroys the handle it held",
      released[:3] == ["StopGrabbing", "CloseDevice", "DestroyHandle"], str(released))
check("so the reconnect's exclusive open succeeds and frames flow again", back and reopen and reopen[0][1] == 0,
      "reopen %s" % reopen)
_, hw = get("/api/v2/health", cam="bottom")
st, rw = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
check("an SDK record without enPixelType/nFrameNum: unknown fields, Mono8 from the frame length, still measures",
      hw["pixel_type"] is None and hw["frame_num"] is None and hw["mono8"] is True and hw["serial"] == "DA5607758"
      and st == 200 and rw["ok"], "%s / %s" % (json.dumps({k: hw[k] for k in ("pixel_type", "frame_num", "mono8")}), rw.get("reason")))

w_top.running = w_bot.running = False
wait_until(lambda: dev_top.open_by is None and dev_bot.open_by is None, 4.0)
check("stopping the workers releases both cameras", dev_top.open_by is None and dev_bot.open_by is None)

# ---------------------------------------------------------------------------------------
# 6. Every frame names its camera: frames from two cameras in one request are refused.
#    (The workers are stopped, so this slot is fed by hand.)
# ---------------------------------------------------------------------------------------
cs.frame_slots["bottom"] = cs.FrameSlot()
stop3 = [False]


def two_cameras():
    k = 0
    while not stop3[0]:
        time.sleep(1.0 / 30)
        k += 1
        cs.frame_slots["bottom"].publish(BOTTOM_FRAMES[0], {
            "cam": "bottom", "serial": "DA5607758" if k % 2 else "DA7777777", "w": BW, "h": BH,
            "frame_num": k, "pixel_type": MONO8, "mono8": True})


th3 = threading.Thread(target=two_cameras, daemon=True)
th3.start()
st, rcc = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
stop3[0] = True
th3.join()
check("frames from two cameras in one request (a reconnect mid-request) -> 409 camera_reconnected, not a"
      " camera_changed naming a calibration that does not exist",
      lambda: st == 409 and rcc["reason"] == "camera_reconnected" and "cal_serial" not in rcc["detail"]
      and {rcc["detail"]["serial"], rcc["detail"]["earlier_serial"]} == {"DA5607758", "DA7777777"},
      lambda: json.dumps(rcc))

# The identity check reads the serial the FRAMES carry, not the one the worker holds now: here
# the worker last opened DA5607758 (the calibrated camera), but every frame came from DA7777777.
store({"kind": "bottom_map", "camera": {"cam": "bottom", "serial": "DA5607758"}, "image": {"w": BW, "h": BH}})
cs.frame_slots["bottom"] = cs.FrameSlot()
stop4 = [False]


def other_camera():
    k = 0
    while not stop4[0]:
        time.sleep(1.0 / 30)
        k += 1
        cs.frame_slots["bottom"].publish(BOTTOM_FRAMES[0], {
            "cam": "bottom", "serial": "DA7777777", "w": BW, "h": BH, "frame_num": k,
            "pixel_type": MONO8, "mono8": True})


th4 = threading.Thread(target=other_camera, daemon=True)
th4.start()
st, rof = get("/api/v2/tip", near="%.2f,%.2f" % tuple(TIP_TRUTH), search_px=40)
stop4[0] = True
th4.join()
check("frames from another camera than the calibrated one -> camera_changed, whatever the worker holds now",
      lambda: cs.camera_state["bottom"]["serial"] == "DA5607758" and st == 409 and rof["reason"] == "camera_changed"
      and rof["detail"]["serial"] == "DA7777777" and rof["detail"]["cal_serial"] == "DA5607758"
      and rof["detail"]["record"] == RID, lambda: json.dumps(rof))

# ---------------------------------------------------------------------------------------
# 7. The reason ids: each one the page must translate is listed in V2_REASONS, so C4's REASONS
#    and C5's VISION_FA can be checked against it. Read off the answers above and off the source.
# ---------------------------------------------------------------------------------------
SEEN_REASONS.add(rcc["reason"])
SEEN_REASONS.update(r["reason"] for r in (rn_, rsc) if r.get("reason"))
src = open(os.path.join(ROOT, "camera_service.py"), encoding="utf-8").read()
in_src = set(re.findall(r'"reason":\s*"([a-z_]+)"', src)) | set(re.findall(r'_V2Refusal\(\d+,\s*"([a-z_]+)"', src)) \
    | set(re.findall(r'reason, detail = "([a-z_]+)"', src)) | set(re.findall(r'return \("([a-z_]+)",', src))
check("every reason id camera_service answers is in V2_REASONS",
      SEEN_REASONS <= set(cs.V2_REASONS) and in_src <= set(cs.V2_REASONS) and len(in_src) >= 16,
      "seen not listed %s; in source not listed %s; %d ids in source" % (
          sorted(SEEN_REASONS - set(cs.V2_REASONS)), sorted(in_src - set(cs.V2_REASONS)), len(in_src)))
check("and V2_REASONS lists no id nothing answers", set(cs.V2_REASONS) <= in_src, str(sorted(set(cs.V2_REASONS) - in_src)))
check("no socket was opened, at any point", not SOCKET_ATTEMPTS, "%d attempts" % len(SOCKET_ATTEMPTS))

# ---------------------------------------------------------------------------------------
# 8. Calibration sessions (commit C4): the page's loop played against FakeRig, the record
#    store, the verdicts, and the refusals that keep a bad calibration out of use.
#    The workers are stopped (section 5); from here the frame slots are fed by the rig.
# ---------------------------------------------------------------------------------------
import hashlib  # noqa: E402
import subprocess  # noqa: E402

import vision_session as vsess  # noqa: E402

t8 = time.time()
check("camera_service imported vision_session", cs.vsess is vsess and cs.VSESS_ERROR is None, str(cs.VSESS_ERROR))
shutil.rmtree(VCAL, ignore_errors=True)
os.makedirs(VCAL)
EVID = tempfile.mkdtemp(prefix="evid-")
cs.EVIDENCE_ROOT = EVID
cs.EVIDENCE_IMAGES = os.path.join(EVID, "images")
cs.EVIDENCE_RECORDS = os.path.join(EVID, "records")
cs.frame_slots["top"], cs.frame_slots["bottom"] = cs.FrameSlot(), cs.FrameSlot()
SERIALS = {"top": "DA6699970", "bottom": "DA5607758"}
SESSION_SEEN = set()    # every reason the session and cal endpoints answered: each must be in REASONS
RECORDS = os.path.join(VCAL, "records")
ACTIVE = os.path.join(VCAL, "active.json")


def rig_publish(cam, img, frame_num):
    """What the capture loop does with a grabbed frame: its metadata, then the camera's slot."""
    h, w = img.shape
    info = types.SimpleNamespace(nFrameNum=frame_num, enPixelType=MONO8, nFrameLen=int(img.size),
                                 nHostTimeStamp=int(time.time() * 1000))
    cs.frame_slots[cam].publish(img, cs._frame_meta(info, w, h, cam, SERIALS[cam]))


def v2(method, path, obj=None, **q):
    """One /api/v2 call as the page makes it (POST from the console's Origin), its answer read
    back through JSON as the page would see it."""
    body = b"" if method == "GET" else json.dumps(obj or {}).encode("utf-8")
    hdrs = {} if method == "GET" else {"Origin": "http://localhost:8080", "Content-Type": "application/json"}
    status, out = cs.v2_dispatch(method, path, {k: [str(v)] for k, v in q.items()}, hdrs, body)
    out = json.loads(cs.vcore.canonical_json(out).decode("utf-8"))
    if out.get("reason"):
        SESSION_SEEN.add(out["reason"])
    return status, out


def play(kind, params, rig, hook=None, calib=None):
    """The page's executor (plan0201 section 6), without the page: begin with a fresh status (and
    calib, the nozzle-calibration data the page holds, as it sends it);
    then each op in turn - a measure op is a sample with the status re-read right before it,
    any other op goes to the rig - with every replace_remaining checked against the soft limits
    before it runs; then finish. hook(rig, op) runs before each op. Stops at the first answer
    that is not ok, as the page does."""
    run = {"samples": [], "replans": [], "replan_problems": [], "sid": None, "end": None, "steps": None}
    start = (rig.status()["x"], rig.status()["y"])
    st, b = v2("POST", "/api/v2/session/begin", {"kind": kind, "params": params, "status": rig.status(), "calib": calib})
    run["begin"] = (st, b)
    if not b.get("ok"):
        return run
    run["sid"] = sid = b["session_id"]
    steps = list(b["steps"])
    k = 0
    while k < len(steps):
        op = steps[k]
        if hook:
            hook(rig, op)
        if op["op"] == "measure":
            st, r = v2("POST", "/api/v2/session/%s/sample" % sid, {"i": op["i"], "status": rig.status()})
            run["samples"].append((st, r))
            if not r.get("ok"):
                run["end"] = (st, r)
                run["steps"] = steps
                return run
            if r.get("replace_remaining") is not None:
                new = r["replace_remaining"]
                run["replans"].append(new)
                run["replan_problems"].append(vsess.check_plan_limits(new, rig.limits, start))
                steps = steps[:k + 1] + new
        else:
            res = rig.apply(op)
            if res.get("error"):
                run["end"] = (None, res)
                run["steps"] = steps
                return run
        k += 1
    run["steps"] = steps
    run["end"] = v2("POST", "/api/v2/session/%s/finish" % sid)
    return run


def all_ok(run):
    return all(st == 200 and r.get("ok") for st, r in run["samples"])


def numbered(steps):
    return all(op["i"] == n and op.get("why_fa") for n, op in enumerate(steps))


def within(steps, start, half, tol=1e-9):
    """Every move of the plan within +-half of the start (tol: a plan rounds its targets to 0.1 um)."""
    return all(abs(op["x"] - start[0]) <= half + tol and abs(op["y"] - start[1]) <= half + tol
               for op in steps if op["op"] == "moveto")


def preview_fd(point_px, g0, div):
    """The preview pixels a fixed feature moves by per +1 mm of gantry X and of Y, by finite
    difference on the rig's own geometry: what cam_* / bcam_* must reproduce."""
    p0 = point_px(g0)
    px, py = point_px(g0 + np.array([1.0, 0.0])), point_px(g0 + np.array([0.0, 1.0]))
    return {"xx": (px - p0)[0] / div, "xy": (px - p0)[1] / div, "yx": (py - p0)[0] / div, "yy": (py - p0)[1] / div}


def bridge_matches(bridge, fd, tol=0.01):
    """Same sign on every element, and within tol of the largest element."""
    if not isinstance(bridge, dict):
        return False
    big = max(abs(v) for v in fd.values())
    return all(np.sign(bridge[k]) == np.sign(fd[k]) and abs(bridge[k] - fd[k]) <= tol * big for k in fd)


def raised_status(fn):
    """The HTTP status of the vision_session.Refusal fn raises, or None."""
    try:
        fn()
    except vsess.Refusal as r:
        return r.status
    return None


def file_sha(name):
    with open(os.path.join(ROOT, name), "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def read_bytes(path):
    with open(path, "rb") as f:
        return f.read()


# --- B1: the plate session, full resolution ----------------------------------------------
Q_T = 1.2e-4
A_TRUE = vs.rot(0.9) @ np.array([[1.003, 0.998 * math.sin(Q_T)], [0.0, 0.998 * math.cos(Q_T)]])
rigA = vs.FakeRig(pose_noise_mm=0.001, seed=81)
rigA.set_top(TW, TH, um_per_px=16.0, rot_deg=181.3, A=A_TRUE)
rigA.start(rig_publish)
t = time.time()
runA = play("plate", {"pitch_mm": 1.0, "plate_mm": 50, "pitch_tol_um": 2}, rigA)
rigA.stop()
print("      (plate session at %dx%d: %.1f s)" % (TW, TH, time.time() - t))
st, bA = runA["begin"]
check("plate begin: ok, a session id, the plan as ops - the upper lamp, then 31 stops - each with i and why_fa",
      lambda: st == 200 and bA["ok"] and len(bA["session_id"]) == 16 and bA["steps"][0] == dict(bA["steps"][0], op="light", cam="upper", state=1)
      and sum(op["op"] == "measure" for op in bA["steps"]) == 31 and numbered(bA["steps"]) and bA["stage"] == "bootstrap"
      and {op["op"] for op in bA["steps"]} == {"light", "moveto", "measure"}, lambda: json.dumps(bA)[:300])
check("plate begin: the envelope the operator confirms - 30 moves, +-16 mm from the start, no nozzle down, every Z known",
      lambda: bA["envelope"]["moves"] == 30 and bA["envelope"]["half_x_mm"] == 16.0 and bA["envelope"]["half_y_mm"] == 16.0
      and bA["envelope"]["nozzle_down"] is None and bA["envelope"]["z"] == [] and bA["envelope"]["r"] == []
      and bA["envelope"]["z_known"] is True and bA["envelope"]["z_unknown"] == [],
      lambda: json.dumps(bA["envelope"]))
check("plate begin: the plan does not open with a move to the start - its first stop is measured where the gantry stands",
      lambda: [op["op"] for op in bA["steps"][:3]] == ["light", "measure", "moveto"] and bA["next_i"] == 1,
      lambda: json.dumps(bA["steps"][:3]))
check("plate: all 31 samples ok, from settled frames of the top camera",
      lambda: all_ok(runA) and len(runA["samples"]) == 31
      and all(r["frames"] >= 2 and r["serial"] == "DA6699970" and r["image"] == {"w": TW, "h": TH} for _s, r in runA["samples"]),
      lambda: json.dumps([r for _s, r in runA["samples"] if not r.get("ok")])[:300])
check("plate: one re-plan, after the 5 bootstrap stops, square on the plate and inside the confirmed +-16 mm",
      lambda: len(runA["replans"]) == 1 and runA["replan_problems"] == [None] and runA["samples"][4][1].get("replace_remaining")
      and within(runA["steps"], rigA.g_ref, 16.0) and numbered(runA["steps"])
      and sum(op["op"] == "measure" for op in runA["steps"]) == 31, lambda: str(runA["replan_problems"]))
st, fA = runA["end"]
check("plate finish: ok, stored, verdict ok, activated at once (no fit_residual)",
      lambda: st == 200 and fA["ok"] and fA["verdict"]["level"] == "ok" and fA["activated"] is True and "reason" not in fA
      and fA["active"]["top_plate"] == fA["record_id"], lambda: json.dumps(fA)[:300])
gA = fA.get("result", {}).get("gantry", {})
check("plate finish: the gantry scales (1.003 / 0.998) recovered within 5e-5",
      lambda: abs(gA["scale_x"] - 1.003) < 5e-5 and abs(gA["scale_y"] - 0.998) < 5e-5,
      lambda: "x %.6f y %.6f (sigma %.1e / %.1e)" % (gA["scale_x"], gA["scale_y"], gA["sigma_x"], gA["sigma_y"]))
# Which of A and the camera's J carries a mirror depends on the frame the first image was indexed
# in; their product (px per gantry mm) does not, and here it is not mirrored.
check("plate finish: squareness 0.12 mrad within 0.15, no mirror overall; pulses/mm suggested, not applied",
      lambda: abs(gA["nonortho_mrad"] - Q_T * 1000) < 0.15 and gA["mirrored"] == fA["result"]["camera"]["mirrored"]
      and gA["ppm_applied"] is False
      and abs(gA["ppm_suggested"][0] - 500.0 / gA["scale_x"]) < 1e-9, lambda: json.dumps({k: gA.get(k) for k in ("nonortho_mrad", "ppm_suggested")}))
fdA = preview_fd(lambda g: rigA.top_point_px(rigA.top_T(rigA.g_ref), g), rigA.g_ref, TW / 960.0)
check("plate finish: cam_preview has the sign (and size, 1 %) of a fixed mark's preview motion on the rig",
      lambda: bridge_matches(fA["result"]["cam_preview"], fdA),
      lambda: "bridge %s / rig %s" % (json.dumps(fA["result"]["cam_preview"]), json.dumps({k: round(v, 3) for k, v in fdA.items()})))
ridA = fA.get("record_id")
storeV = vsess.Store(VCAL)
check("plate record: id top_plate-<16 hex>, and it verifies against its id and its samples sidecar",
      lambda: re.match(r"^top_plate-[0-9a-f]{16}\Z", ridA) and storeV.verify(ridA) == (True, None), lambda: str(ridA))
recA = storeV.get(ridA) if ridA else {}
check("plate record: the sidecar's sha256 and size are in the record, with every stop's dots",
      lambda: recA["samples"]["sha256"] == hashlib.sha256(read_bytes(os.path.join(RECORDS, ridA + ".samples.json"))).hexdigest()
      and recA["samples"]["n"] == 31 and len(json.loads(read_bytes(os.path.join(RECORDS, ridA + ".samples.json")))["samples"]) == 31
      and all(len(s["P"]) == len(s["ij"]) >= 9 for s in json.loads(read_bytes(os.path.join(RECORDS, ridA + ".samples.json")))["samples"]))
swA = recA.get("provenance", {}).get("software") or {}
check("plate record: software provenance - sha256 of vision_core.py, vision_session.py, camera_service.py; python, cv2, numpy",
      lambda: swA["sha256"] == {n: file_sha(n) for n in ("vision_core.py", "vision_session.py", "camera_service.py")}
      and swA["python"] == sys.version.split()[0] and swA["cv2"] == cv2.__version__ and swA["numpy"] == np.__version__,
      lambda: json.dumps(swA))
check("plate record: the camera, serial and image size later frames are held to; the datum; the pitch and its certificate",
      lambda: recA["camera"]["cam"] == "top" and recA["camera"]["serial"] == "DA6699970" and recA["camera"]["serial_matches_doc"] is True
      and recA["image"] == {"w": TW, "h": TH} and recA["provenance"]["datum_id"] == rigA.datum_id
      and recA["provenance"]["plate"] == {"pitch_mm": 1.0, "pitch_tol_um": 2.0, "plate_mm": 50.0}
      and recA["schema"] == "smt-vcal/1" and recA["session"]["id"] == runA["sid"], lambda: json.dumps(recA.get("camera")))
check("active.json points to it", lambda: json.loads(read_bytes(ACTIVE))["top_plate"] == ridA, lambda: read_bytes(ACTIVE).decode())
st, caA = v2("GET", "/api/v2/cal/active")
check("GET cal/active: the top_plate summary (verified) and its cam_preview bridge; no bottom map yet",
      lambda: st == 200 and caA["top_plate"]["id"] == ridA and caA["top_plate"]["verified"] is True and caA["top_plate"]["verdict"] == "ok"
      and caA["bridges"]["cam_preview"] == fA["result"]["cam_preview"] and caA["bottom_map"] is None and caA["bridges"]["bcam_preview"] is None
      and caA["top_plate"]["key_fa"], lambda: json.dumps(caA)[:300])
st, crA = v2("GET", "/api/v2/cal/record/" + str(ridA))
check("GET cal/record/<id>: the record, verified and active",
      lambda: st == 200 and crA["verified"] is True and crA["active"] is True and crA["record"]["id"] == ridA
      and crA["record"]["result"]["gantry"]["scale_x"] == gA["scale_x"], lambda: json.dumps(crA)[:200])
calA = [r for r in cs._read_records(limit=100) if r.get("cal_record") == ridA]
check("plate evidence: the first and last frames, full resolution JPEG, kind and outcome 'calibration', naming the record",
      lambda: len(fA["images"]) == 2 and sorted(r["image"] for r in calA) == sorted(fA["images"])
      and all(r["kind"] == "calibration" and r["outcome"] == "calibration" and r["session"] == runA["sid"] for r in calA)
      and all(cv2.imread(cs._image_path(d), cv2.IMREAD_GRAYSCALE).shape == (TH, TW) for d in fA["images"])
      and [e["which"] for e in recA["evidence"]] == ["first", "last"] and [e["image"] for e in recA["evidence"]] == fA["images"],
      lambda: json.dumps(calA)[:300])

# --- B1 with a mirror: the camera's image, then the plate itself face down ------------------
for label, kw in (("a mirrored camera", {"mirror": True, "A": A_TRUE}),
                  ("the plate face down (A mirrored)", {"A": A_TRUE @ np.diag([1.0, -1.0])})):
    rigM = vs.FakeRig(pose_noise_mm=0.001, seed=87)
    rigM.set_top(1536, 1024, um_per_px=16.0, rot_deg=181.3, **kw)
    rigM.start(rig_publish)
    runM = play("plate", {"pitch_mm": 1.0, "plate_mm": 50}, rigM)
    rigM.stop()
    st, fM = runM["end"] or (None, {})
    gM = fM.get("result", {}).get("gantry", {})
    fdM = preview_fd(lambda g: rigM.top_point_px(rigM.top_T(rigM.g_ref), g), rigM.g_ref, 1536 / 960.0)
    check("plate with %s: every stop indexed, scales within 5e-5, cam_preview's sign right, record verifies" % label,
          lambda: all_ok(runM) and fM["ok"] and abs(gM["scale_x"] - 1.003) < 5e-5 and abs(gM["scale_y"] - 0.998) < 5e-5
          and gM["mirrored"] != fM["result"]["camera"]["mirrored"]
          and bridge_matches(fM["result"]["cam_preview"], fdM) and storeV.verify(fM["record_id"]) == (True, None),
          lambda: "%s; scales %s %s; bridge %s / rig %s" % (
              json.dumps(fM)[:160] if not fM.get("ok") else "ok", gM.get("scale_x"), gM.get("scale_y"),
              json.dumps(fM.get("result", {}).get("cam_preview")), json.dumps({k: round(v, 3) for k, v in fdM.items()})))

# --- B1 with the plate bought for the machine (DEVision HC9-36-1.5), begun with no params ---------
# 9 x 9 dots at a 3 mm pitch - at most 81 at a stop - under the full-resolution top camera at 16
# um/px (Mark.tup, unmeasured): a lens with about 1 % barrel at the corners, the plate turned 3.7
# deg, a gantry 0.3 % long in X and 0.3 % short in Y with 1 mrad of squareness, 0.05 px of centroid
# noise, and the plate's printed frame in view. The 36 mm glass is smaller than the 49 x 33 mm
# field, so what it rests on is in view at every stop: here 400 dot-sized features (1.6 mm) over
# +-60 mm of it, none on the glass - without the off-plate rule they end this run as
# index_ambiguous, a plate that "moved". The joint fit must be the cubic - from the dots of every
# stop, not of one - and grade ok. (The same session with a 1.5x smaller field, and the fit a
# per-stop median would have chosen, are T6b in test_vision_core.py.)
A_HC9 = vs.rot(3.7) @ np.array([[1.003, 0.997 * math.sin(1e-3)], [0.0, 0.997 * math.cos(1e-3)]])
rig9 = vs.FakeRig(pose_noise_mm=0.001, seed=97)
rig9.set_top(TW, TH, um_per_px=16.0, rot_deg=181.3 + 3.7, A=A_HC9, k1=vs.corner_k1(TW, TH, -0.01),
             centroid_noise_px=0.05, clutter=(400, 60.0, 19.5, 1.6), **vs.HC9_36_1_5)
rig9.start(rig_publish)
t = time.time()
run9 = play("plate", {}, rig9)
rig9.stop()
print("      (HC9-36-1.5 plate session at %dx%d: %.1f s)" % (TW, TH, time.time() - t))
st, b9 = run9["begin"]
st, f9 = run9["end"] or (None, {})
r9 = f9.get("result", {})
g9 = r9.get("gantry", {})
check("plate with no params: the HC9-36-1.5's defaults - 3 mm pitch, 36 mm plate, 31 stops within +-11.52 mm (0.32 x 36)",
      lambda: b9["ok"] and b9["envelope"]["half_x_mm"] == 11.52 and b9["envelope"]["half_y_mm"] == 11.52
      and sum(op["op"] == "measure" for op in b9["steps"]) == 31 and r9["pitch_mm"] == 3.0 and r9["plate_mm"] == 36.0,
      lambda: json.dumps(b9.get("envelope")))
check("HC9: every stop indexed with the frame in view, at most 81 dots each; finish ok, verdict ok, activated at once",
      lambda: all_ok(run9) and len(run9["samples"]) == 31 and f9["ok"] and f9["verdict"]["level"] == "ok"
      and f9["activated"] is True and len(r9["dots_per_pose"]) == 31 and max(r9["dots_per_pose"]) <= 81,
      lambda: json.dumps({k: f9.get(k) for k in ("reason", "detail", "verdict")})[:400]
      + json.dumps([r.get("detail") for _s, r in run9["samples"] if not r.get("ok")])[:300])
off9 = [r.get("live", {}).get("off_plate") for _s, r in run9["samples"]]
check("HC9: what lies round the glass is dropped as off the plate (%s at %d of 31 stops) - not counted against the"
      " index, not fitted" % (sum(v or 0 for v in off9), sum(bool(v) for v in off9)),
      lambda: all(isinstance(v, int) for v in off9) and sum(bool(v) for v in off9) >= 10, json.dumps(off9))
# Pose 0's half of the rule, on one wide view (74 x 49 mm at 36 um/px) where index_lattice takes
# some of those features onto the plate's lattice: dropped before the fit, every plate dot kept.
img_w, _ij_w, _px_w = vs.render_dots(2048, 1366, vs.cam_matrix(36.0, 181.3 + 3.7), (0.237, -0.411),
                                     k1=vs.corner_k1(2048, 1366, -0.01), noise=2.0, ss=2,
                                     clutter=(400, 60.0, 19.5, 1.6), **vs.HC9_36_1_5)
m_all, m_on = vsess.measure_dots_first(img_w, 3.0), vsess.measure_dots_first(img_w, 3.0, 36.0)
check("measure_dots_first with plate_mm: what index_lattice took onto the lattice beyond the glass (%s of %s) is dropped"
      " before the fit; the plate's 81 dots are all kept; on_plate is plate_mm / 2 plus a pitch" % (
          m_on.get("n_off_plate"), len(m_all.get("ij", []))),
      lambda: m_all["ok"] and m_on["ok"] and m_all["n_off_plate"] == 0 and m_on["n_off_plate"] > 0
      and len(m_on["ij"]) + m_on["n_off_plate"] == len(m_all["ij"]) and np.abs(m_on["ij"]).max() * 3.0 <= 21.0
      and int((np.abs(m_on["ij"]) <= 4).all(axis=1).sum()) == 81 and m_on["fit"]["n"] == m_all["fit"]["n"] == 81
      and list(vsess.on_plate([[7, -7], [8, 0], [0, -8]], 3.0, 36.0)) == [True, False, False],
      lambda: json.dumps({k: (m.get("n_off_plate"), len(m.get("ij", [])), m.get("fit", {}).get("n")) for k, m in
                          (("all", m_all), ("on", m_on))}))
check("HC9: the joint fit is the cubic - %s lens dots over %s of the frame, where one stop sees %s (min %s)"
      % (r9.get("lens_dots"), r9.get("hull_frac") and round(r9["hull_frac"], 2), r9.get("dots_per_pose_median"),
         r9.get("dots_per_pose_min")),
      lambda: r9["deg"] == 3 and r9["lens_dots"] == r9["n_dots"] - 31 + 1 and r9["hull_frac"] >= 0.6
      and r9["dots_per_pose_median"] < 100 and r9["dots_per_pose_min"] >= 16)
check("HC9: back at the start, the plate is where it was (repeat %s um, graded at 10)" % (
      r9.get("repeat_um") is not None and round(r9["repeat_um"], 2)),
      lambda: r9["repeat_um"] is not None and r9["repeat_um"] < 5.0)
check("HC9: intrinsic rms at the centroid noise (< 1.5 um); gantry scales (1.003 / 0.997) within 1e-4, squareness 1 mrad"
      " within 0.15",
      lambda: r9["intrinsic_rms_um"] < 1.5 and abs(g9["scale_x"] - 1.003) < 1e-4 and abs(g9["scale_y"] - 0.997) < 1e-4
      and abs(g9["nonortho_mrad"] - 1.0) < 0.15,
      lambda: "rms %.2f um, max %.2f um, gantry %.2f um; scales %.6f / %.6f (sigma %.1e); %.3f mrad" % (
          r9["intrinsic_rms_um"], r9["intrinsic_max_um"], r9["gantry_rms_um"], g9["scale_x"], g9["scale_y"],
          g9["sigma_x"], g9["nonortho_mrad"]))
fd9 = preview_fd(lambda g: rig9.top_point_px(rig9.top_T(rig9.g_ref), g), rig9.g_ref, TW / 960.0)
check("HC9: the verdict grades each stop's dots, the union hull and the return to the start (no median per stop, no lens"
      " dots); cam_preview's sign and size right; the record names the plate (3.0 mm, 2 um, 36 mm) and verifies",
      lambda: [c["id"] for c in f9["verdict"]["checks"]] == ["intrinsic_rms_um", "intrinsic_max_um", "gantry_rms_um", "n_poses",
                                                              "dots_per_pose_min", "hull_frac", "repeat_um"]
      and bridge_matches(r9["cam_preview"], fd9)
      and storeV.get(f9["record_id"])["provenance"]["plate"] == {"pitch_mm": 3.0, "pitch_tol_um": 2.0, "plate_mm": 36.0}
      and storeV.verify(f9["record_id"]) == (True, None),
      lambda: json.dumps(f9["verdict"]["checks"])[:300])

# Leave the full-resolution record active: the bottom map below names it.
v2("POST", "/api/v2/cal/activate", {"id": ridA})

# --- B2: the bottom-camera map with nozzle 1's tip, at 29.2 and at 3.75 um/px -------------
# Gantry repeatability per scale: 1.5 um at 29.2 um/px, 0.75 um at 3.75 um/px (0.2 px), so the
# plan's J tolerance (1e-3) stays over three standard errors of the fit away at both.
for um, noise in ((3.75, 0.00075), (29.2, 0.0015)):     # 29.2 last: its record stays active
    J_true = (1000.0 / um) * vs.rot(178.6) @ np.diag([1.0, -1.0])
    rigB = vs.FakeRig(pose_noise_mm=noise, seed=82)
    rigB.z[1] = 6.0         # nozzle 1 lowered to focus over the camera by hand, before the run
    rigB.z[3] = 1.0         # and nozzle 3 left 1 mm down: the plan raises it before any move
    rigB.set_bottom(BW, BH, J_true, TIP_REF)
    rigB.start(rig_publish)
    t = time.time()
    runB = play("tipgrid", {"nozzle": 1}, rigB)
    rigB.stop()
    st, bB = runB["begin"]
    st, fB = runB["end"] or (None, {})
    rB = fB.get("result", {})
    print("      (tip grid at %.2f um/px: %.1f s)" % (um, time.time() - t))
    check("tipgrid %.2f: begin - lower lamp, nozzle 3 raised and waited for, nozzle 1 left down at its hand-set depth" % um,
          lambda: [op["op"] for op in bB["steps"][:5]] == ["light", "z", "wait", "measure", "moveto"] and bB["steps"][1]["nozzle"] == 3
          and bB["steps"][1]["mm"] == 0.0 and bB["steps"][2]["ms"] == 400 and bB["envelope"]["nozzle_down"]["nozzle"] == 1
          and bB["envelope"]["nozzle_down"]["z_mm"] == 6.0 and sum(op["op"] == "measure" for op in bB["steps"]) == 28
          and bB["envelope"]["moves"] == 28 and bB["envelope"]["z_known"] is True,
          lambda: json.dumps(bB)[:300])
    J_fit = np.array(rB.get("J", np.zeros((2, 2))), dtype=float)
    relJ = float(np.abs(J_fit - J_true).max() / np.abs(J_true).max())
    H_fov = 0.25 * min(BW, BH) / float(np.linalg.norm(J_true, 2))
    check("tipgrid %.2f: 28 samples, one re-plan after 3 stops, inside the limits; J relative error < 1e-3" % um,
          lambda: all_ok(runB) and len(runB["samples"]) == 28 and len(runB["replans"]) == 1 and runB["replan_problems"] == [None]
          and runB["samples"][2][1].get("replace_remaining") and fB["ok"] and relJ < 1e-3 and numbered(runB["steps"]),
          lambda: "relJ %.1e, rms %s px, %s" % (relJ, rB.get("rms_px"), json.dumps(fB)[:200] if not fB.get("ok") else ""))
    if um > 10:
        check("tipgrid 29.2: H stays at max_half_mm (2 mm fits the field), verdict ok, activated",
              lambda: rB["half_mm"] == 2.0 and within(runB["steps"], rigB.g_ref, 2.0) and fB["verdict"]["level"] == "ok"
              and fB["activated"] is True, lambda: "H %s, verdict %s" % (rB.get("half_mm"), fB.get("verdict", {}).get("level")))
    else:
        H_exp = vsess.tip_grid_half(J_true, BW, BH, 2.0, rigB.tip_px(1, rigB.g_ref), rB.get("tip_r_px", 0.0))
        # The session shrinks H with J_est from the three bootstrap stops, so it matches the value
        # the TRUE J gives to within that estimate (2 %), not exactly.
        check("tipgrid 3.75: H shrinks from 2 mm to the field of view (%.2f mm by the 0.25-frame rule, the tip kept inside)"
              % H_fov, lambda: rB["half_mm"] < 1.0 and abs(rB["half_mm"] - H_exp) < 0.02 * H_exp
              and within(runB["steps"], rigB.g_ref, rB["half_mm"], tol=5e-5),
              lambda: "H %.4f (%.4f from the true J)" % (rB["half_mm"], H_exp))
    fdB = preview_fd(lambda g: rigB.tip_px(1, g), rigB.g_ref, 2.0)
    check("tipgrid %.2f: bcam_preview has the sign (and size) of the tip's preview motion on the rig" % um,
          lambda: bridge_matches(rB["bcam_preview"], fdB),
          lambda: "bridge %s / rig %s" % (json.dumps(rB.get("bcam_preview")), json.dumps({k: round(v, 3) for k, v in fdB.items()})))
    recB = storeV.get(fB["record_id"]) if fB.get("record_id") else {}
    check("tipgrid %.2f: the record - bottom camera's serial and size, verifies; the true scale through the active plate" % um,
          lambda: recB["camera"]["serial"] == "DA5607758" and recB["image"] == {"w": BW, "h": BH}
          and storeV.verify(recB["id"]) == (True, None) and rB["top_plate_id"] == ridA and rB["um_per_px_true"] > 0
          and rB["um_per_px_true_why"] is None and rB["n_distinct"] == 27 and rB["n"] == 28 and rB["mirrored"] is True and recB["provenance"]["software"]["sha256"] == swA["sha256"],
          lambda: json.dumps(recB.get("camera")))
    if um > 10:
        ridB = fB.get("record_id")
st, caB = v2("GET", "/api/v2/cal/active")
check("GET cal/active after an ok bottom map: both bridges", lambda: caB["bottom_map"]["id"] == ridB
      and caB["bridges"]["bcam_preview"] == storeV.get(ridB)["result"]["bcam_preview"], lambda: json.dumps(caB)[:200])

# --- refusals ------------------------------------------------------------------------------
# A plate that moves in the middle of the run: the dots are not where the plan predicts.
rigE = vs.FakeRig(pose_noise_mm=0.001, seed=84)
rigE.set_top(1536, 1024, A=A_TRUE)
rigE.start(rig_publish)
n_records = len(os.listdir(RECORDS))


def knock(rig, op):
    if op["op"] == "measure" and op["pose"] == 7 and not getattr(rig, "knocked", False):
        rig.knocked = True
        rig.move_plate(0.6, 0.6)


runE = play("plate", {"pitch_mm": 1.0, "plate_mm": 50}, rigE, hook=knock)
rigE.stop()
st, rE = runE["end"]
check("a plate moved by 0.6 pitch mid-run -> index_ambiguous at that stop, abort, nothing stored",
      lambda: st == 200 and rE["ok"] is False and rE["reason"] == "index_ambiguous" and rE["abort"] is True
      and rE["detail"]["k"] == 8 and len(os.listdir(RECORDS)) == n_records and cs._session is None
      and len(runE["samples"]) == 8, lambda: json.dumps(rE)[:300])
st, rE2 = v2("POST", "/api/v2/session/%s/sample" % runE["sid"], {"i": 0, "status": rigE.status()})
check("... and the session is gone: a further sample is 404 not_found", st == 404 and rE2["reason"] == "not_found", json.dumps(rE2))

# A start near the soft limit: the whole plan is refused before any step runs.
rigF = vs.FakeRig(x=25.0, y=250.0)
rigF.set_top(1536, 1024)
runF = play("plate", {"pitch_mm": 1.0, "plate_mm": 50}, rigF)
st, bF = runF["begin"]
check("a begin 5 mm inside the soft limit -> 409 plan_outside_limits, naming step 11 (X=9), d 11 mm; no op ran, no session",
      lambda: st == 409 and bF["reason"] == "plan_outside_limits" and bF["detail"]["k"] == 11 and bF["detail"]["x"] == 9.0
      and bF["detail"]["d"] == 11.0 and rigF.log == [] and cs._session is None and runF["sid"] is None, lambda: json.dumps(bF))

# One session at a time, and never taken over behind its page's back.
rigG = vs.FakeRig()
rigG.z[1] = 6.0
st, g1 = v2("POST", "/api/v2/session/begin", {"kind": "tipgrid", "params": {"nozzle": 1}, "status": rigG.status()})
st2, g2 = v2("POST", "/api/v2/session/begin", {"kind": "plate", "status": rigG.status()})
check("a second begin while a session is active -> 409 session_busy, naming the session that holds it",
      lambda: g1["ok"] and st2 == 409 and g2["reason"] == "session_busy" and g2["detail"]["session_id"] == g1["session_id"]
      and g2["detail"]["kind"] == "tipgrid" and g2["detail"]["why"] == "another_session" and g2["detail"]["busy"] is False
      and cs._session.id == g1["session_id"], lambda: json.dumps(g2))
live = cs._session
live.busy.acquire()
st, gb = v2("POST", "/api/v2/session/%s/sample" % g1["session_id"], {"i": g1["next_i"], "status": rigG.status()})
st_q, gq = v2("GET", "/api/v2/session/" + g1["session_id"])
live.busy.release()
check("a sample while another request on the session runs -> 409 session_busy, abort false (not a second measurement at"
      " once); the session is still live, and says it is busy",
      lambda: st == 409 and gb["reason"] == "session_busy" and gb["detail"]["why"] == "request_in_progress" and gb["abort"] is False
      and st_q == 200 and gq["busy"] is True, lambda: json.dumps([gb, gq]))
st, gi = v2("POST", "/api/v2/session/%s/sample" % g1["session_id"], {"i": g1["next_i"] + 1, "status": rigG.status()})
st5, gf = v2("POST", "/api/v2/session/%s/finish" % g1["session_id"])
check("a sample out of order is 400 (abort false), a finish before the last stop 409 session_incomplete; the session stays",
      lambda: st == 400 and gi["reason"] == "bad_request" and gi["abort"] is False and st5 == 409
      and gf["reason"] == "session_incomplete" and gf["abort"] is False and cs._session is live, lambda: json.dumps(gi) + json.dumps(gf))
live.t_active -= 600.0      # ten minutes with nobody asking: the page at an ask step, or in its confirm dialog
st, g3 = v2("POST", "/api/v2/session/begin", {"kind": "plate", "status": rigG.status()})
st_a, ga = v2("GET", "/api/v2/session/" + g1["session_id"])
check("a session idle for ten minutes is still not taken over: begin is session_busy with its idle time, and the session"
      " lives on (GET session/<id> ok, its next step)",
      lambda: st == 409 and g3["reason"] == "session_busy" and g3["detail"]["session_id"] == g1["session_id"]
      and g3["detail"]["idle_s"] >= 600.0 and cs._session is live and live.core.ended is None
      and st_a == 200 and ga["ok"] and ga["next_i"] == g1["next_i"] and ga["kind"] == "tipgrid" and ga["busy"] is False,
      lambda: json.dumps([g3, ga])[:300])
st6, c1 = v2("POST", "/api/v2/session/%s/cancel" % g1["session_id"])
st, g4 = v2("POST", "/api/v2/session/%s/sample" % g1["session_id"], {"i": g1["next_i"], "status": rigG.status()})
st4f, g4f = v2("POST", "/api/v2/session/%s/finish" % g1["session_id"])
st4g, g4g = v2("GET", "/api/v2/session/" + g1["session_id"])
check("taking over is cancel by that id: the cancelled session's sample, finish and GET are 404 not_found, abort true",
      lambda: c1 == {"ok": True, "session_id": g1["session_id"], "cancelled": True, "kind": "tipgrid"}
      and (st, g4["reason"], g4["abort"]) == (404, "not_found", True) and (st4f, g4f["reason"], g4f["abort"]) == (404, "not_found", True)
      and (st4g, g4g["reason"], g4g["abort"]) == (404, "not_found", True), lambda: json.dumps([c1, g4, g4f, g4g]))
over = []
for fn in (lambda: live.core.measure_spec(g1["next_i"]), live.core.finish):
    try:
        fn()
    except vsess.Refusal as r:
        over.append((r.status, r.reason, r.abort, r.detail.get("why")))
check("a session that is over refuses its own steps with abort true (session_over), not as a step to ask again",
      over == [(409, "not_found", True, "session_over")] * 2, str(over))
st, g5 = v2("POST", "/api/v2/session/begin", {"kind": "plate", "status": rigG.status()})
st7, c2 = v2("POST", "/api/v2/session/%s/cancel" % g5.get("session_id"))
st8, c3 = v2("POST", "/api/v2/session/%s/cancel" % g5.get("session_id"))
check("then the new begin is ok; cancel ends it, and cancelling again is harmless",
      lambda: st == 200 and g5["ok"] and "replaced" not in g5 and c2["cancelled"] is True and c3["ok"] and c3["cancelled"] is False
      and cs._session is None, lambda: json.dumps([g5.get("reason"), c2, c3]))

# A gantry that is not where the plan put it: a lost move, then a datum that changed.
for why in ("xy", "datum"):
    rigP = vs.FakeRig(seed=86)
    rigP.z[1] = 6.0
    rigP.set_bottom(BW, BH, J_B, TIP_REF)
    rigP.start(rig_publish)
    moves = []

    def lose(rig, op, why=why):
        if op["op"] == "moveto":
            moves.append(op["i"])
            if why == "xy" and len(moves) == 5:
                rig.drop.add(op["i"])           # the 5th move (to stop 6) never arrives
        if why == "datum" and op["op"] == "measure" and op["pose"] == 1:
            rig.datum_id = "rehomed000002"     # a Reset re-homed the machine between two stops

    runP = play("tipgrid", {"nozzle": 1}, rigP, hook=lose)
    rigP.stop()
    st, rP = runP["end"]
    check("a %s -> pose_mismatch at that stop, abort, the session gone" % ("lost move" if why == "xy" else "datum changed mid-run"),
          lambda: st == 200 and rP["reason"] == "pose_mismatch" and rP["abort"] is True and rP["detail"]["why"] == why
          and rP["detail"]["k"] == (6 if why == "xy" else 2) and cs._session is None, lambda: json.dumps(rP)[:300])

# P1 (2026-11-11): a home-switch datum keeps the SAME datum_id across Resets, so datum_id alone no longer says "homed again". The session
# compares the datum EVENT (the server's datum_event_id): a Reset in the middle of a run, landing in the same frame, still ends it.
rigE = vs.FakeRig(seed=87, datum_id="sh-0123456789", datum_event_id="ev-first")
rigE.z[1] = 6.0
rigE.set_bottom(BW, BH, J_B, TIP_REF)
rigE.start(rig_publish)


def rehome_same_frame(rig, op):
    if op["op"] == "measure" and op["pose"] == 1:
        rig.datum_event_id = "ev-second"       # Reset again: same stable frame id, a new datum event


runE = play("tipgrid", {"nozzle": 1}, rigE, hook=rehome_same_frame)
rigE.stop()
stE, rE = runE["end"]
check("a Reset in the same frame mid-run (same datum_id, new datum_event_id) -> pose_mismatch: why datum, at that stop, abort",
      lambda: stE == 200 and rE["reason"] == "pose_mismatch" and rE["abort"] is True and rE["detail"]["why"] == "datum"
      and rE["detail"]["k"] == 2 and rE["detail"]["datum_id"] == "sh-0123456789"
      and rE["detail"]["datum_event_at_begin"] == "ev-first" and rE["detail"]["datum_event_id"] == "ev-second" and cs._session is None,
      lambda: json.dumps(rE)[:300])
# ... and the same run with no Reset is not stopped by the event id (the status carries it, and it stays the same).
rigE2 = vs.FakeRig(seed=88, datum_id="sh-0123456789", datum_event_id="ev-first")
rigE2.z[1] = 6.0
rigE2.set_bottom(BW, BH, J_B, TIP_REF)
rigE2.start(rig_publish)
runE2 = play("tipgrid", {"nozzle": 1}, rigE2)
rigE2.stop()
stE2, rE2 = runE2["end"]
check("the same run with the datum event unchanged is not ended by it",
      lambda: stE2 == 200 and rE2.get("reason") != "pose_mismatch" and rE2.get("ok") is True, lambda: json.dumps(rE2)[:300])
check("the status subset a session keeps carries the datum event (STATUS_KEYS), and the session holds it apart from the frame's id",
      lambda: vsess.status_subset(rigE2.status()).get("datum_event_id") == "ev-first"
      and vsess.status_subset(rigE2.status()).get("datum_id") == "sh-0123456789"
      and vsess._datum_event({"datum_id": "x"}) == "x" and vsess._datum_event({"datum_id": "x", "datum_event_id": ""}) == "x"
      and vsess._datum_event({"datum_id": "x", "datum_event_id": "e"}) == "e" and vsess._datum_event(None) is None)

# The tip not in view at the first stop: plan0201 section 7's ask step. The operator jogs it into
# the image and presses continue; where he left the gantry is the new start.
rigK = vs.FakeRig(pose_noise_mm=0.0015, seed=89)
rigK.z[1] = 6.0
rigK.set_bottom(BW, BH, J_B, TIP_REF, offsets={1: (25.0, 0.0)})      # 25 mm off: outside a 37 mm field
rigK.start(rig_publish)


def jog_in(rig, op):
    if op["op"] == "ask":
        rig.jog(-25.0, 0.0)


runK = play("tipgrid", {"nozzle": 1}, rigK, hook=jog_in)
rigK.stop()
st, fK = runK["end"]
rK0 = runK["samples"][0][1]
askK = (rK0.get("replace_remaining") or [{}, {}])[:2]
check("tip not in view at the first stop -> ok, and an ask op (tip_not_found, nozzle 1, section 7's text), then the"
      " measurement again marked rejog",
      lambda: rK0["ok"] and rK0["live"]["stage"] == "ask" and askK[0]["op"] == "ask" and askK[0]["reason"] == "tip_not_found"
      and askK[0]["detail"] == {"n": 1} and "۱" in askK[0]["fa"] and askK[1]["op"] == "measure" and askK[1]["rejog"] is True
      and askK[1]["pose"] == 0 and askK[1]["i"] == askK[0]["i"] + 1, lambda: json.dumps(rK0)[:300])
J_K = np.array(fK.get("result", {}).get("J", np.zeros((2, 2))), dtype=float)
recK = storeV.get(fK["record_id"]) if fK.get("record_id") else {}
check("after the jog the run starts from where the operator left the gantry: re-planned there, inside +-2 mm of it, stored",
      lambda: all_ok(runK) and fK["ok"] and recK["session"]["start"] == [275.0, 250.0]
      and recK["session"]["start_at_begin"] == [300.0, 250.0] and len(recK["session"]["start_moves"]) == 1
      and within(runK["steps"][runK["steps"].index(askK[1]):], (275.0, 250.0), 2.0) and numbered(runK["steps"])
      and float(np.abs(J_K - J_B).max() / np.abs(J_B).max()) < 1e-3 and len(runK["replans"]) == 3
      and runK["replan_problems"] == [None, None, None], lambda: json.dumps(fK)[:300])
rigK2 = vs.FakeRig(seed=90)
rigK2.z[1] = 6.0
rigK2.set_bottom(BW, BH, J_B, TIP_REF, offsets={1: (25.0, 0.0)})
rigK2.start(rig_publish)
runK2 = play("tipgrid", {"nozzle": 1}, rigK2)                          # nobody jogs
rigK2.stop()
st, rK2 = runK2["end"]
check("asked 3 times and the tip still not in view -> tip_not_found, abort, the session gone",
      lambda: [r["ok"] for _s, r in runK2["samples"]] == [True, True, True, False] and rK2["reason"] == "tip_not_found"
      and rK2["abort"] is True and rK2["detail"]["n"] == 1 and cs._session is None, lambda: json.dumps(rK2)[:300])

# The part kinds are built (C7): with no parameters each is refused for what it lacks, never not_available.
# What a tip grid needs before it may begin follows.
later = {k: v2("POST", "/api/v2/session/begin", {"kind": k, "params": {}, "status": rigG.status()}) for k in ("part", "part_turns", "part_verify")}
check("part / part_turns / part_verify are built (C7): no parameters -> 400 bad_request naming what is missing; LATER_KINDS is empty",
      lambda: all(st == 400 and r["reason"] == "bad_request" for st, r in later.values()) and vsess.LATER_KINDS == {}
      and later["part"][1]["detail"]["param"] == "params.nozzle" and later["part_verify"][1]["detail"]["param"] == "params.part"
      and cs._session is None, lambda: json.dumps(later)[:300])
rigQ = vs.FakeRig()
st, q0 = v2("POST", "/api/v2/session/begin", {"kind": "tipgrid", "params": {"nozzle": 1}, "status": rigQ.status()})
rigQ.z[1] = 6.0
rigQ.z_unhomed = [1]
st1, q1 = v2("POST", "/api/v2/session/begin", {"kind": "tipgrid", "params": {"nozzle": 1}, "status": rigQ.status()})
rigQ.z_unhomed = []
st2, q2 = v2("POST", "/api/v2/session/begin", {"kind": "tipgrid", "params": {"nozzle": 1, "max_half_mm": 9}, "status": rigQ.status()})
check("tipgrid refused before it begins: nozzle 1 not lowered to focus (ref_focus_not_set), not homed (nozzle_unhomed),"
      " a parameter out of range (bad_request)",
      lambda: st == 409 and q0["reason"] == "ref_focus_not_set" and st1 == 409 and q1["reason"] == "nozzle_unhomed"
      and st2 == 400 and q2["reason"] == "bad_request" and q2["detail"]["param"] == "params.max_half_mm" and cs._session is None,
      lambda: json.dumps([q0, q1, q2])[:300])

# Plate parameters whose bootstrap (2 mm, 0.3 pitch) would leave the third of the plate the page
# promises; a plate session before any head reset (every Z unknown); a nozzle the reset did not home.
pq = {pm: v2("POST", "/api/v2/session/begin", {"kind": "plate", "params": {"pitch_mm": pm[0], "plate_mm": pm[1]},
                                                "status": rigQ.status()}) for pm in ((10.0, 5.0), (0.5, 6.0))}
st, pq_ok = v2("POST", "/api/v2/session/begin", {"kind": "plate", "params": {"pitch_mm": 1.0, "plate_mm": 6.25}, "status": rigQ.status()})
v2("POST", "/api/v2/session/%s/cancel" % pq_ok.get("session_id"))
check("plate refused when its bootstrap would go further than a third of the plate (10 mm pitch on 5 mm, 6 mm plate);"
      " 6.25 mm with a 1 mm pitch fits, within +-2 mm",
      lambda: all(st_ == 400 and r["reason"] == "bad_request" and r["detail"]["param"] == "params.plate_mm"
                  and r["detail"]["boot_mm"] > r["detail"]["half_mm"] for st_, r in pq.values())
      and st == 200 and pq_ok["envelope"]["half_x_mm"] == 2.0 and pq_ok["envelope"]["half_y_mm"] == 2.0 and cs._session is None,
      lambda: json.dumps([r for _s, r in pq.values()] + [pq_ok.get("envelope")])[:400])
rigZ = vs.FakeRig()
rigZ.z_homed = False
st, zq0 = v2("POST", "/api/v2/session/begin", {"kind": "plate", "status": rigZ.status()})
rigZ.z_homed, rigZ.z_unhomed = True, [2]
rigZ.z[2] = 6.0         # what the server last sent it: the reset did not see it reach the top
st1, zq1 = v2("POST", "/api/v2/session/begin", {"kind": "plate", "status": rigZ.status()})
v2("POST", "/api/v2/session/%s/cancel" % zq1.get("session_id"))
rigZ.z[1] = 6.0
st2, zq2 = v2("POST", "/api/v2/session/begin", {"kind": "tipgrid", "params": {"nozzle": 1}, "status": rigZ.status()})
v2("POST", "/api/v2/session/%s/cancel" % zq2.get("session_id"))
check("a plate session before any head reset -> 409 z_unknown; a nozzle the reset did not home is in the envelope as"
      " z_unknown (z_known false), never passed off as up, and is not 'raised' by the plan (plate and tip grid alike)",
      lambda: st == 409 and zq0["reason"] == "z_unknown" and zq0["detail"]["why"] == "not_homed"
      and st1 == 200 and zq1["envelope"]["z_known"] is False and zq1["envelope"]["z_unknown"] == [2]
      and not any(op["op"] == "z" and op["nozzle"] == 2 for op in zq1["steps"])
      and st2 == 200 and zq2["envelope"]["z_known"] is False and zq2["envelope"]["z_unknown"] == [2]
      and zq2["envelope"]["nozzle_down"]["nozzle"] == 1 and cs._session is None,
      lambda: json.dumps([zq0, zq1.get("envelope"), zq2.get("envelope")])[:400])

# The gantry moved between begin and the run (another window's jog while this page sat in its
# confirm dialog): the plan opens with the first measurement, not a move to its start, so the run
# ends there with pose_mismatch and no move of the plan is ever sent.
rigJ = vs.FakeRig(seed=92)
rigJ.z[1] = 6.0


def jog_away(rig, op):
    if op["i"] == 0 and not getattr(rig, "jogged", False):
        rig.jogged = True
        rig.jog(-150.0, 0.0)


runJ = play("tipgrid", {"nozzle": 1}, rigJ, hook=jog_away)
st, rJ = runJ["end"]
check("the gantry jogged 150 mm between begin and the run -> pose_mismatch at the first stop, abort, and not one move of"
      " the plan was applied (the nozzle stays where the operator put it)",
      lambda: st == 200 and rJ["reason"] == "pose_mismatch" and rJ["abort"] is True and rJ["detail"]["k"] == 1
      and rJ["detail"]["why"] == "xy" and [e for e in rigJ.log if e[1] == "moveto" and e[0] != "jog"] == []
      and len(runJ["samples"]) == 1 and cs._session is None, lambda: json.dumps(rJ)[:300] + " " + str(rigJ.log))

# A tip started near the image edge: the grid would shrink to a few tens of um, so the run ends
# after the bootstrap rather than map the camera over nothing.
rigN = vs.FakeRig(pose_noise_mm=0.0015, seed=93)
rigN.z[1] = 6.0
rigN.set_bottom(BW, BH, J_B, np.array([20.0, 500.0]))
rigN.start(rig_publish)
n_records = len(os.listdir(RECORDS))
runN = play("tipgrid", {"nozzle": 1}, rigN)
rigN.stop()
st, rN = runN["end"]
check("a tip 20 px from the image edge -> tip_near_edge at stop 3 (the grid would keep under half the field allows), abort,"
      " nothing stored",
      lambda: st == 200 and rN["reason"] == "tip_near_edge" and rN["abort"] is True and rN["detail"]["k"] == 3
      and rN["detail"]["half_mm"] < 0.5 * rN["detail"]["min_half_mm"] and rN["detail"]["min_half_mm"] == 1.0
      and len(os.listdir(RECORDS)) == n_records and cs._session is None, lambda: json.dumps(rN)[:300])

# The gantry's own scale is what the plate measures: reported, not gated, as far as the bootstrap
# can index through it (SCALE_RANGE); beyond, scale_mismatch names both possible causes' figures.
for s_g in (1.15, 1.28):
    rigS = vs.FakeRig(pose_noise_mm=0.001, seed=61)
    rigS.set_top(1536, 1024, um_per_px=16.0, rot_deg=181.3, A=vs.rot(0.9) @ np.diag([s_g, s_g]))
    rigS.start(rig_publish)
    runS = play("plate", {"pitch_mm": 1.0, "plate_mm": 50}, rigS)
    rigS.stop()
    st, fS = runS["end"] or (None, {})
    if s_g < 1.25:
        gS = fS.get("result", {}).get("gantry", {})
        check("a gantry 15 %% long, the pitch entered right: the run finishes and reports the scale (%.5f / %.5f), and the"
              " pulses/mm it suggests" % (gS.get("scale_x", 0), gS.get("scale_y", 0)),
              lambda: fS["ok"] and abs(gS["scale_x"] - s_g) < 5e-4 and abs(gS["scale_y"] - s_g) < 5e-4
              and abs(gS["ppm_suggested"][0] - 500.0 / gS["scale_x"]) < 1e-9 and gS["ppm_applied"] is False,
              lambda: json.dumps(fS)[:300])
        # Back to the full-resolution plate record: the bottom maps below name it.
        v2("POST", "/api/v2/cal/activate", {"id": ridA})
    else:
        check("a gantry 28 % long -> scale_mismatch at stop 3 with both scales and the range, abort (the pitch entered, or"
              " the gantry's pulses/mm, is that far off)",
              lambda: fS["ok"] is False and fS["reason"] == "scale_mismatch" and fS["abort"] is True and fS["detail"]["k"] == 3
              and abs(fS["detail"]["scale_x"] - s_g) < 0.02 and (fS["detail"]["lo"], fS["detail"]["hi"]) == vsess.SCALE_RANGE
              and cs._session is None, lambda: json.dumps(fS)[:300])

# A bad fit: stored with verdict fail for the history, never activated, refused on activate.
active_before = read_bytes(ACTIVE)
rigH = vs.FakeRig(seed=85)
rigH.z[1] = 6.0
rigH.set_bottom(BW, BH, J_B, TIP_REF)
rigH.start(rig_publish)


def shake(rig, op):
    if op["op"] == "measure" and op["pose"] == 2:
        rig.pose_noise_mm = 0.06       # after the bootstrap: 60 um of scatter on every later stop


runH = play("tipgrid", {"nozzle": 1}, rigH, hook=shake)
rigH.stop()
st, fH = runH["end"]
ridH = fH.get("record_id")
check("a forced bad fit (60 um of gantry scatter) is stored with verdict fail, not activated, and says fit_residual in um",
      lambda: st == 200 and fH["ok"] and fH["verdict"]["level"] == "fail" and fH["activated"] is False
      and fH["reason"] == "fit_residual" and fH["detail"]["level"] == "fail" and fH["detail"]["x"] > fH["detail"]["lim"]
      and fH["detail"]["id"] == ridH and storeV.verify(ridH) == (True, None) and read_bytes(ACTIVE) == active_before,
      lambda: json.dumps({k: fH.get(k) for k in ("verdict", "reason", "detail")})[:400])
st, aH = v2("POST", "/api/v2/cal/activate", {"id": ridH})
check("activate refuses the fail-level record (409 fit_residual), and active.json is byte for byte unchanged",
      lambda: st == 409 and aH["reason"] == "fit_residual" and aH["detail"]["id"] == ridH and read_bytes(ACTIVE) == active_before,
      lambda: json.dumps(aH)[:300])

# A warn-level record waits for one click, and then is used.
recW = dict(storeV.get(ridB))
recW.pop("id")
recW["verdict"] = vsess.verdict_for("bottom_map", dict(recW["result"], rms_px=0.45))
recW["result"] = dict(recW["result"], rms_px=0.45)
ridW = storeV.save(recW)
st, aW = cs.v2_dispatch("POST", "/api/v2/cal/activate", {"id": [ridW]}, {"Origin": "http://127.0.0.1:8085"}, b"")
check("a warn-level record is activated by cal/activate?id= (the one click), and active.json then names it",
      lambda: recW["verdict"]["level"] == "warn" and st == 200 and aW["active"]["bottom_map"] == ridW
      and json.loads(read_bytes(ACTIVE))["bottom_map"] == ridW and json.loads(read_bytes(ACTIVE))["top_plate"] == ridA,
      lambda: json.dumps(aW)[:300])
st, aB = v2("POST", "/api/v2/cal/activate", {"id": ridB})
st2, aX = v2("POST", "/api/v2/cal/activate", {"id": "bottom_map-0000000000000000"})
st3, aY = v2("POST", "/api/v2/cal/activate", {"id": "../active"})
check("an ok record can be re-activated; an id with no record is 404, a malformed one 400",
      lambda: st == 200 and aB["active"]["bottom_map"] == ridB and st2 == 404 and aX["reason"] == "not_found"
      and st3 == 400 and aY["reason"] == "bad_request", lambda: json.dumps([aX, aY]))

# History, newest first.
st, hi = v2("GET", "/api/v2/cal/history")
rows = hi.get("rows", [])
st_b, hib = v2("GET", "/api/v2/cal/history", kind="bottom_map", limit=2)
st_x, hix = v2("GET", "/api/v2/cal/history", kind="plate")
st_l, hil = v2("GET", "/api/v2/cal/history", limit=0)
check("GET cal/history: every record, newest first, the fail one listed but not active; kind and limit filter",
      lambda: st == 200 and len(rows) == len([n for n in os.listdir(RECORDS) if not n.endswith(".samples.json")])
      and [r["created_utc"] for r in rows] == sorted((r["created_utc"] for r in rows), reverse=True)
      and {r["id"]: (r["verdict"], r["active"]) for r in rows}[ridH] == ("fail", False)
      and sum(r["active"] for r in rows) == 2 and all(r["key_fa"] for r in rows)
      and len(hib["rows"]) == 2 and all(r["kind"] == "bottom_map" for r in hib["rows"])
      and st_x == 400 and hix["reason"] == "bad_request" and st_l == 400, lambda: json.dumps(rows)[:300])

# Records are immutable: a changed byte no longer verifies, and is refused on activate.
pathB = os.path.join(RECORDS, ridB + ".json")
origB = read_bytes(pathB)
tam = json.loads(origB.decode("utf-8"))
tam["result"]["rms_px"] = 0.01          # a better-looking fit, typed in by hand
with open(pathB, "wb") as f:
    f.write(cs.vcore.canonical_json(tam))
okT, whyT = storeV.verify(ridB)
st, aT = v2("POST", "/api/v2/cal/activate", {"id": ridB})
st2, rT = v2("GET", "/api/v2/cal/record/" + ridB)
st3, caT = v2("GET", "/api/v2/cal/active")
with open(pathB, "wb") as f:
    f.write(origB)
check("a record edited by hand no longer verifies: activate is 500 internal_error, cal/record says verified false",
      lambda: okT is False and "hash" in whyT and st == 500 and aT["reason"] == "internal_error" and rT["verified"] is False,
      lambda: "%s / %s" % (whyT, json.dumps(aT)[:200]))
check("... and while it is the active bottom map, cal/active withholds its bridge and result (verified false, why)"
      " - a bridge drives centring moves and Set-Datum - and still serves the top camera's",
      lambda: st3 == 200 and caT["bottom_map"]["id"] == ridB and caT["bottom_map"]["verified"] is False and "hash" in caT["bottom_map"]["why"]
      and caT["bottom_map"]["result"] is None and caT["bridges"]["bcam_preview"] is None and caT["bridges"]["cam_preview"] == storeV.get(ridA)["result"]["cam_preview"],
      lambda: json.dumps(caT.get("bridges")))

# An active plate record edited by hand (its A doubled): a bottom map made while it is active
# takes no scale from it, and says why.
pathA = os.path.join(RECORDS, ridA + ".json")
origA = read_bytes(pathA)
tamA = json.loads(origA.decode("utf-8"))
tamA["result"]["gantry"]["A"] = (2.0 * np.asarray(tamA["result"]["gantry"]["A"])).tolist()
with open(pathA, "wb") as f:
    f.write(cs.vcore.canonical_json(tamA))
vact = cs._verified_active()
rigT = vs.FakeRig(pose_noise_mm=0.0015, seed=91)
rigT.z[1] = 6.0
rigT.set_bottom(BW, BH, J_B, TIP_REF)
rigT.start(rig_publish)
runT = play("tipgrid", {"nozzle": 1}, rigT)
rigT.stop()
st, caU = v2("GET", "/api/v2/cal/active")
with open(pathA, "wb") as f:
    f.write(origA)
st, fT = runT["end"] or (None, {})
rT_ = fT.get("result", {})
check("a tip grid run while the active top_plate record does not verify: the session is handed {id, verified false, why}"
      " and no result; the new bottom map has um_per_px_true None, why top_plate_unverified, and names no top_plate_id",
      lambda: vact["top_plate"] == {"id": ridA, "kind": "top_plate", "verified": False, "why": vact["top_plate"]["why"]}
      and "hash" in vact["top_plate"]["why"] and fT["ok"] and rT_["um_per_px_true"] is None and rT_["top_plate_id"] is None
      and rT_["um_per_px_true_why"] == "top_plate_unverified" and rT_["top_plate_unverified"]["id"] == ridA
      and storeV.verify(fT["record_id"]) == (True, None) and caU["bridges"]["cam_preview"] is None
      and caU["top_plate"]["verified"] is False, lambda: json.dumps({k: rT_.get(k) for k in ("um_per_px_true", "um_per_px_true_why", "top_plate_id")}))
v2("POST", "/api/v2/cal/activate", {"id": ridB})
try:
    storeV._write_once(pathB, origB + b" ")
    overwrote = True
except ValueError:
    overwrote = False
check("and a record file is never overwritten with other content", not overwrote and read_bytes(pathB) == origB)
check("the same record saved twice is the same id and the same file",
      lambda: storeV.save(recW) == ridW and vsess.Store.id_of(recW) == ridW)

# The evidence frames survive pruning, whatever the budget.
ok_digest = cs._store_image(b"\xff\xd8 an ok placement, prunable \xff\xd9")
cs._append_record({"t": time.time(), "iso": "2026-10-18T00:00:00Z", "cam": "bottom", "kind": "pick_verify",
                   "image": ok_digest, "bytes": 30, "width": 1, "height": 1, "outcome": "ok"})
cal_imgs = sorted({r["image"] for r in cs._read_records(limit=1000) if r.get("kind") == "calibration"})
budget0 = cs.EVIDENCE_IMAGE_BUDGET_BYTES
cs.EVIDENCE_IMAGE_BUDGET_BYTES = 0
pr = cs._prune_images()
cs.EVIDENCE_IMAGE_BUDGET_BYTES = budget0
check("with the image budget at 0, pruning removes the ok placement image and keeps every calibration frame",
      lambda: not os.path.exists(cs._image_path(ok_digest)) and len(cal_imgs) >= 12
      and all(os.path.exists(cs._image_path(d)) for d in cal_imgs) and pr["removed"] == 1,
      lambda: "%s; %d calibration images" % (json.dumps(pr), len(cal_imgs)))
check("'calibration' is an evidence kind", "calibration" in cs.EVIDENCE_KINDS)

# --- B3: the nozzles' axes, focus depths and offsets (commit C6), on the active bottom map ---------
# Four nozzles at known axis offsets (machine mm), runouts of 5 to 30 um, each with its own focus
# depth, seen through the mirrored bottom camera (J_B) whose map ridB is active again above. The
# seeds the page sends (nozzle-calibration.json) are a few tenths of a mm off the truth, as factory
# offsets are; nozzle 2 is ticked but the last head reset did not home it.
OFF6 = {1: (0.0, 0.0), 3: (-30.02, 0.013), 4: (-45.011, -0.021), 6: (-75.03, 0.008)}
RUN6 = {1: (0.012, 0.0), 3: (0.0, 0.005), 4: (-0.021, 0.021), 6: (0.0, -0.02)}       # 12, 5, 29.7 and 20 um
FOC6 = {1: 6.0, 3: 6.2, 4: 5.8, 6: 6.1}
SEED6 = {"offset_frame": "nozzle_1", "nozzles": {"1": {"offset_x_mm": 0.0, "offset_y_mm": 0.0},
                                                 "2": {"offset_x_mm": -15.0, "offset_y_mm": 0.0},
                                                 "3": {"offset_x_mm": -30.3, "offset_y_mm": 0.2},
                                                 "4": {"offset_x_mm": -44.8, "offset_y_mm": -0.3},
                                                 "6": {"offset_x_mm": -75.2, "offset_y_mm": 0.1}}}
J_Bi = np.linalg.inv(J_B)


def rig6(seed, focus=None, z1=6.0):
    rig = vs.FakeRig(pose_noise_mm=0.001, seed=seed)
    rig.z[1] = z1               # nozzle 1 lowered by hand to focus over the bottom camera
    rig.z_unhomed = [2]
    rig.z[2] = 4.0              # what was last sent to nozzle 2: its height is unknown
    rig.set_bottom(BW, BH, J_B, TIP_REF, offsets=OFF6, focus_mm=focus or FOC6, depth_mm=2.5, runout_mm=RUN6,
                   defocus_px_per_mm=3.0)
    rig.down_at_moves = []
    return rig


def watch6(rig, op):
    """Before every move of the plan: the nozzles the rig was last told to put down (nozzle 2's
    height is unknown, and is left out)."""
    if op["op"] == "moveto":
        rig.down_at_moves.append([n for n, z in rig.z.items() if z > 0 and n not in rig.z_unhomed])


def g_star6(rig, n):
    """The truth: the commanded gantry pose that puts nozzle n's axis on the bottom image centre."""
    return rig.g_ref - np.asarray(OFF6[n]) + J_Bi @ (C_BOT - TIP_REF)


def um(a, b):
    return 1000.0 * float(np.hypot(*(np.asarray(a, dtype=float) - np.asarray(b, dtype=float))))


n_rec6 = len(os.listdir(RECORDS))
rig6A = rig6(201)
rig6A.start(rig_publish)
t6 = time.time()
run6 = play("axes", {"nozzles": [1, 2, 3, 4, 6]}, rig6A, hook=watch6, calib=SEED6)
rig6A.stop()
print("      (B3 on 4 nozzles: %.1f s)" % (time.time() - t6))
st, b6 = run6["begin"]
st, f6 = run6["end"] or (None, {})
r6 = f6.get("result", {})
noz6 = r6.get("nozzles", {})
env6 = b6.get("envelope", {})
check("axes begin: the lamp first, nozzle 2 skipped (unhomed, listed as unknown), no nozzle kept down while the gantry moves,"
      " each nozzle's deepest Z at most nozzle 1's hand-set depth + 0.5 mm, stations may follow nozzle 1's axis by 2 mm",
      lambda: st is not None and b6["ok"] and b6["steps"][0]["op"] == "light" and env6["skipped"] == [{"nozzle": 2, "reason": "nozzle_unhomed"}]
      and env6["z_unknown"] == [2] and env6["nozzle_down"] is None and env6["nozzles"] == [1, 3, 4, 6]
      and all(z["mm"] <= 6.5 for z in env6["z_max"]) and env6["recentre_mm"] == 2.0 and env6["sweep_mm"] == [5.0, 6.5]
      and env6["moves"] == 3, lambda: json.dumps(env6)[:400])
check("axes: every sample ok, the re-plans inside the soft limits, stored with verdict ok and activated",
      lambda: all_ok(run6) and len(run6["samples"]) == 68 and all(p is None for p in run6["replan_problems"]) and f6["ok"]
      and f6["verdict"]["level"] == "ok" and f6["activated"] is True and f6["kind"] == "nozzle_axes" and numbered(run6["steps"]),
      lambda: json.dumps({k: f6.get(k) for k in ("ok", "reason", "detail", "verdict")})[:400])
d_err = {n: um(np.asarray(noz6[str(n)]["axis_pose"]) - np.asarray(noz6["1"]["axis_pose"]),
               g_star6(rig6A, n) - g_star6(rig6A, 1)) for n in (3, 4, 6)} if noz6 else {}
check("axes: d_n = g_n* - g_1* recovered within 3 um for nozzles 3, 4, 6, and g_1* itself within 3 um",
      lambda: max(d_err.values()) < 3.0 and um(r6["g_1_star"], g_star6(rig6A, 1)) < 3.0,
      lambda: "d errors %s um, g_1* %.2f um" % ({n: round(e, 2) for n, e in d_err.items()}, um(r6["g_1_star"], g_star6(rig6A, 1))))
check("axes: runouts recovered within 2 um (12, 5, 29.7, 20 um), each circle's rms under 2 um, 8 angles each",
      lambda: all(abs(noz6[str(n)]["runout_um"] - 1000.0 * math.hypot(*RUN6[n])) < 2.0 and noz6[str(n)]["rms_um"] < 2.0
                  and noz6[str(n)]["n_angles"] == 8 for n in (1, 3, 4, 6)),
      lambda: str({n: (round(noz6[str(n)]["runout_um"], 2), round(noz6[str(n)]["rms_um"], 2)) for n in (1, 3, 4, 6)}))
check("axes: each focus_z_steps within one sweep step (25 steps) of the nozzle's true focus (600, 620, 580, 610)",
      lambda: all(abs(noz6[str(n)]["focus_z_steps"] - 100.0 * FOC6[n]) <= 25 for n in (1, 3, 4, 6)),
      lambda: str({n: noz6[str(n)]["focus_z_steps"] for n in (1, 3, 4, 6)}))
prop6 = r6.get("proposal") or {}
check("axes: the proposal is the truth in the nozzle_1 frame - centre g_1*, nozzle 1 at 0, 0, off_n = axis_n - axis_1 within"
      " 3 um, each with its focus and runout; nozzle 2 not in it",
      lambda: prop6["offset_frame"] == "nozzle_1" and prop6["nozzles"]["1"]["offset_x_mm"] == 0.0 and prop6["nozzles"]["1"]["offset_y_mm"] == 0.0
      and um([prop6["bottom_camera_center"]["x_mm"], prop6["bottom_camera_center"]["y_mm"]], g_star6(rig6A, 1)) < 3.0
      and all(um([prop6["nozzles"][str(n)]["offset_x_mm"], prop6["nozzles"][str(n)]["offset_y_mm"]],
                 np.asarray(OFF6[n]) - np.asarray(OFF6[1])) < 3.0 for n in (3, 4, 6))
      and sorted(prop6["nozzles"]) == ["1", "3", "4", "6"] and prop6["datum_id"] == rig6A.datum_id
      and all(prop6["nozzles"][str(n)]["focus_z_steps"] == noz6[str(n)]["focus_z_steps"] for n in (1, 3, 4, 6))
      and r6["proposal_reason"] is None, lambda: json.dumps(prop6)[:400])
z_cmds = [op for op in run6["steps"] if op["op"] == "z"]
check("axes on the rig: every nozzle up before every move, net R 0 on every nozzle, every Z back at 0, no Z command deeper"
      " than 6.5 mm, nozzle 2 never commanded",
      lambda: len(rig6A.down_at_moves) == 3 and all(d == [] for d in rig6A.down_at_moves)
      and all(v == 0 for v in rig6A.r.values()) and all(rig6A.z[n] == 0.0 for n in (1, 3, 4, 6)) and rig6A.z[2] == 4.0
      and max(op["mm"] for op in z_cmds) <= 6.5 and not any(op.get("nozzle") == 2 for op in run6["steps"]),
      lambda: "down %s, r %s, z %s" % (rig6A.down_at_moves, rig6A.r, {n: z for n, z in rig6A.z.items() if z}))
rec6 = storeV.get(f6["record_id"]) if f6.get("record_id") else {}
st, ca6 = v2("GET", "/api/v2/cal/active")
check("axes: the record - nozzle 2 as skipped, the stations followed nozzle 1's axis, an evidence frame per nozzle, verifies,"
      " and is the active nozzle_axes",
      lambda: rec6["kind"] == "nozzle_axes" and rec6["result"]["nozzles"]["2"] == {"skipped": "nozzle_unhomed"}
      and rec6["result"]["stations_followed_axis"]["applied"] is True
      and {e["which"] for e in rec6["evidence"]} >= {"first", "last", "nozzle_1", "nozzle_3", "nozzle_4", "nozzle_6"}
      and storeV.verify(rec6["id"]) == (True, None) and ca6["nozzle_axes"]["id"] == f6["record_id"]
      and rec6["result"]["bottom_map_id"] == ridB and rec6["provenance"]["bottom_map_id"] == ridB,
      lambda: json.dumps({k: rec6.get("result", {}).get(k) for k in ("stations_followed_axis", "bottom_map_id")})[:300])

# A nozzle whose seed is 25 mm off: its tip is not in the image at its station; the ask step, the
# operator's jog, and the run goes on from where he left the gantry.
SEED6H = json.loads(json.dumps(SEED6))
SEED6H["nozzles"]["4"]["offset_x_mm"] = -45.011 + 25.0


def jog6(rig, op):
    watch6(rig, op)
    if op["op"] == "ask" and not getattr(rig, "asked", False):
        rig.asked = op
        rig.jog(25.0, 0.0)


rig6H = rig6(202)
rig6H.start(rig_publish)
run6H = play("axes", {"nozzles": [1, 4]}, rig6H, hook=jog6, calib=SEED6H)
rig6H.stop()
st, f6H = run6H["end"] or (None, {})
r6H = f6H.get("result", {})
ask6 = getattr(rig6H, "asked", {}) or {}
check("axes: a nozzle not in view at its station -> an ask (tip_not_found, nozzle 4); after the jog the run goes on and ends ok,"
      " the jog recorded, nozzle 4's offset still within 3 um",
      lambda: ask6.get("reason") == "tip_not_found" and ask6.get("detail") == {"n": 4} and "۴" in ask6.get("fa", "")
      and all_ok(run6H) and f6H["ok"] and f6H["verdict"]["level"] == "ok" and len(r6H["jogs"]) == 1 and r6H["jogs"][0]["nozzle"] == 4
      and abs(r6H["jogs"][0]["to"][0] - r6H["jogs"][0]["from"][0] - 25.0) < 0.002
      and um([r6H["proposal"]["nozzles"]["4"]["offset_x_mm"], r6H["proposal"]["nozzles"]["4"]["offset_y_mm"]],
             np.asarray(OFF6[4]) - np.asarray(OFF6[1])) < 3.0 and all(d == [] for d in rig6H.down_at_moves),
      lambda: json.dumps({"ask": ask6, "jogs": r6H.get("jogs"), "end": f6H.get("reason")})[:400])

# A nozzle whose focus is beyond the window: skipped, raised, the run goes on.
rig6F = rig6(203, focus={**FOC6, 3: 6.9})
rig6F.start(rig_publish)
run6F = play("axes", {"nozzles": [1, 3]}, rig6F, hook=watch6, calib=SEED6)
rig6F.stop()
st, f6F = run6F["end"] or (None, {})
r6F = f6F.get("result", {})
skip3 = [r for _s, r in run6F["samples"] if (r.get("live") or {}).get("skipped")]
check("axes: nozzle 3's sharpest view at the edge of the sweep -> focus_not_found, skipped and raised (net R 0, never turned),"
      " and the run ends ok on nozzle 1 alone",
      lambda: f6F["ok"] and r6F["nozzles"]["3"]["skipped"] == "focus_not_found" and r6F["nozzles"]["3"]["a"] == 5.0
      and r6F["nozzles"]["3"]["b"] == 6.5 and len(skip3) == 1 and rig6F.z[3] == 0.0 and rig6F.r[3] == 0
      and sorted(r6F["proposal"]["nozzles"]) == ["1"] and f6F["verdict"]["level"] == "ok",
      lambda: json.dumps({"n3": r6F.get("nozzles", {}).get("3"), "end": f6F.get("reason")})[:400])

# Nozzle 1 not in the run: axes stored, no offsets proposed.
rig6R = rig6(204)
rig6R.start(rig_publish)
run6R = play("axes", {"nozzles": [4]}, rig6R, hook=watch6, calib=SEED6)
rig6R.stop()
st, f6R = run6R["end"] or (None, {})
r6R = f6R.get("result", {})
check("axes without nozzle 1: nozzle 1 raised before the first move, nozzle 4's axis stored, no proposal"
      " (reference_nozzle_missing)",
      lambda: f6R["ok"] and r6R["proposal"] is None and r6R["proposal_reason"] == "reference_nozzle_missing"
      and r6R["g_1_star"] is None and r6R["nozzles"]["4"]["d_mm"] is None and rig6R.down_at_moves == [[]]
      and run6R["steps"][1] == dict(run6R["steps"][1], op="z", nozzle=1, mm=0.0), lambda: json.dumps(r6R.get("nozzles"))[:300])

# A head board that ignores Z: the sweep sees one picture - z_not_moved, the run ends, nothing stored.
n_rec6Z = len(os.listdir(RECORDS))
rig6Z = rig6(205)
rig6Z.freeze_z()
rig6Z.start(rig_publish)
run6Z = play("axes", {"nozzles": [1, 3]}, rig6Z, hook=watch6, calib=SEED6)
rig6Z.stop()
st, e6Z = run6Z["end"] or (None, {})
check("axes on a rig that ignores Z: z_not_moved at the end of nozzle 1's sweep (abort), the session gone, nothing stored,"
      " and the gantry never moved",
      lambda: e6Z["reason"] == "z_not_moved" and e6Z["abort"] is True and e6Z["detail"]["n"] == 1
      and e6Z["detail"]["rel"] < e6Z["detail"]["lim"] and len(run6Z["samples"]) == 8 and cs._session is None
      and len(os.listdir(RECORDS)) == n_rec6Z and rig6Z.down_at_moves == [], lambda: json.dumps(e6Z)[:300])

# --- B3 on the rig, the corners of the C6 review ---------------------------------------------------
# Nozzles 3 and 4 without nozzle 1: the reference is nozzle 3, whose station is 30 mm from G. Nozzle 4's
# tip is expected where nozzle 3's was, moved by J for the move from nozzle 3's G (which is G itself).
# Before _expected_px kept that G, nozzle 4 was looked for off the image and the run asked for a jog.
rig6N = rig6(207)
rig6N.start(rig_publish)
run6N = play("axes", {"nozzles": [3, 4]}, rig6N, hook=watch6, calib=SEED6)
rig6N.stop()
st, f6N = run6N["end"] or (None, {})
r6N = f6N.get("result", {})
check("axes with nozzles 3 and 4 and no nozzle 1: nozzle 4's tip is found where it is expected (no ask, no jog), every sample"
      " ok, the two axes 15 mm apart within 3 um, and no proposal (reference_nozzle_missing)",
      lambda: all_ok(run6N) and f6N["ok"] and not any(op.get("op") == "ask" for op in run6N["steps"])
      and r6N["jogs"] == [] and r6N["proposal"] is None and r6N["proposal_reason"] == "reference_nozzle_missing"
      and sorted(r6N["nozzles"]) == ["3", "4"]
      and um(np.asarray(r6N["nozzles"]["4"]["axis_pose"]) - np.asarray(r6N["nozzles"]["3"]["axis_pose"]),
             g_star6(rig6N, 4) - g_star6(rig6N, 3)) < 3.0,
      lambda: json.dumps({"end": f6N.get("reason"), "asks": [op for op in run6N["steps"] if op.get("op") == "ask"][:1]})[:300])


def rig6_shifted(seed, dx):
    """rig6 with every nozzle's true offset moved dx mm in x: nozzle 1's axis is dx from where the
    gantry stood, and every offset relative to nozzle 1 is what it was."""
    rig = rig6(seed)
    rig.set_bottom(BW, BH, J_B, TIP_REF, offsets={n: (x + dx, y) for n, (x, y) in OFF6.items()}, focus_mm=FOC6,
                   depth_mm=2.5, runout_mm=RUN6, defocus_px_per_mm=3.0)
    return rig


# Nozzle 1's offset moved 2.5 mm in x, so its true axis is 2.5 mm from where the other nozzles' offsets put it; from the
# gantry's start pose the shift is the rig's truth (about 2.1 mm in x, the start is not on the axis), beyond recentre_mm
# (2.0). So the later stations stay where the plan put them (beyond_limit, not applied), nozzle 3 is still found where
# its planned station brings it, and the proposal still holds the nozzle_1 offsets.
rig6B = rig6_shifted(208, 2.5)
s6B = (rig6B.status()["x"], rig6B.status()["y"])
shift6B_true = g_star6(rig6B, 1) - np.array([2.5, 0.0]) - np.asarray(s6B)     # the rig's axis of nozzle 1, less the move
rig6B.start(rig_publish)
run6B = play("axes", {"nozzles": [1, 3]}, rig6B, hook=watch6, calib=SEED6)
rig6B.stop()
st, f6B = run6B["end"] or (None, {})
r6B = f6B.get("result", {})
rc6B = r6B.get("stations_followed_axis", {})
mv6B = [(op["x"], op["y"]) for op in run6B["steps"] if op["op"] == "moveto"]
check("axes: nozzle 1's axis beyond recentre_mm from the start (the shift is the rig's truth, over 2 mm in x): the later stations"
      " stay where they were planned (why beyond_limit, not applied), nozzle 3 is still found, and the proposal is the truth in"
      " the nozzle_1 frame",
      lambda: f6B["ok"] and all_ok(run6B) and f6B["verdict"]["level"] == "ok" and rc6B["applied"] is False
      and rc6B["why"] == "beyond_limit" and rc6B["limit_mm"] == 2.0 and abs(rc6B["shift_mm"][0]) > 2.0
      and um(rc6B["shift_mm"], shift6B_true) < 3.0 and mv6B[0] == (round(s6B[0] + 30.3, 4), round(s6B[1] - 0.2, 4))
      and not any(op.get("op") == "ask" for op in run6B["steps"])
      and um([r6B["proposal"]["nozzles"]["3"]["offset_x_mm"], r6B["proposal"]["nozzles"]["3"]["offset_y_mm"]],
             np.asarray(OFF6[3]) - np.asarray(OFF6[1])) < 3.0,
      lambda: json.dumps({"rc": rc6B, "truth": [round(float(v), 4) for v in shift6B_true], "first_move": mv6B[:1],
                          "end": f6B.get("reason")})[:300])

# R that does not turn nozzle 1: its eight views show one place, which is no circle above the floor. Nozzle 1 is the
# reference, so the run ends after its closure: R back to net 0, nothing stored, nozzle 1 left down (its Z-up is never
# sent), and the gantry never went to nozzle 3.
n_rec6T = len(os.listdir(RECORDS))
rig6T = rig6(209)
rig6T.freeze_r()
rig6T.start(rig_publish)
run6T = play("axes", {"nozzles": [1, 3]}, rig6T, hook=watch6, calib=SEED6)
rig6T.stop()
st, e6T = run6T["end"] or (None, {})
check("axes on a rig whose R does not turn nozzle 1: r_not_turned at nozzle 1's closure (abort, the run ends), nothing stored,"
      " R back to net 0, nozzle 1 left down, and the gantry never sent to nozzle 3",
      lambda: e6T["reason"] == "r_not_turned" and e6T["abort"] is True and e6T["detail"]["n"] == 1
      and e6T["detail"]["tip_spread_um"] < vsess.AXES_TURN_FLOOR_UM and e6T["detail"]["floor_um"] == 3.0
      and len(os.listdir(RECORDS)) == n_rec6T and rig6T.r[1] == 0 and rig6T.z[1] == 6.0
      and not any(kind == "moveto" for _i, kind, _o in rig6T.log) and cs._session is None,
      lambda: json.dumps(e6T)[:300])

# R that does not turn nozzle 3 only: nozzle 3 is skipped (r_not_turned), the run goes on and ends ok on nozzle 1, the
# verdict fails on r_turned_3 (so the page writes nothing), and the proposal lists nozzle 1 alone.
rig6S = rig6(211)
rig6S.freeze_r([3])
rig6S.start(rig_publish)
run6S = play("axes", {"nozzles": [1, 3]}, rig6S, hook=watch6, calib=SEED6)
rig6S.stop()
st, f6S = run6S["end"] or (None, {})
r6S = f6S.get("result", {})
check("axes with nozzle 3's R not turning it: nozzle 3 skipped (r_not_turned, with its tip movement), the run ends ok on"
      " nozzle 1, the verdict fails on r_turned_3, the proposal lists nozzle 1 alone, and nothing is activated",
      lambda: f6S["ok"] and r6S["nozzles"]["3"]["skipped"] == "r_not_turned" and r6S["nozzles"]["3"]["floor_um"] == 3.0
      and r6S["nozzles"]["3"]["tip_spread_um"] < 3.0 and r6S["nozzles"]["1"].get("skipped") is None
      and f6S["verdict"]["level"] == "fail" and {c["id"]: c["level"] for c in f6S["verdict"]["checks"]}.get("r_turned_3") == "fail"
      and sorted(r6S["proposal"]["nozzles"]) == ["1"] and f6S.get("activated") is not True and rig6S.z[3] == 0.0 and rig6S.r[3] == 0,
      lambda: json.dumps({"n3": r6S.get("nozzles", {}).get("3"), "level": f6S.get("verdict", {}).get("level")})[:300])


# The focus sweep's sharpness swings from frame to frame (every other frame blurred): not settled, of kind sharpness. The
# frames are the rig's, with a publish that blurs the odd ones only while the sweep is measured.
def _blur_odd(flag):
    def publish(cam, img, frame_num):
        if flag[0] and cam == "bottom" and frame_num % 2:
            img = cv2.GaussianBlur(img, (0, 0), 3.0)
        rig_publish(cam, img, frame_num)
    return publish


flag6W = [False]


def swing6(rig, op):
    watch6(rig, op)
    flag6W[0] = op["op"] == "measure" and op.get("stage") == "sweep"


rig6W = rig6(210)
rig6W.start(_blur_odd(flag6W))
run6W = play("axes", {"nozzles": [1]}, rig6W, hook=swing6, calib=SEED6)
rig6W.stop()
st, e6W = run6W["end"] or (None, {})
# A not_settled sample does not end the session (abort false), so the page cancels the run it stopped (vcalEnd).
st_c6W, c6W = v2("POST", "/api/v2/session/%s/cancel" % run6W["sid"])
check("axes: the not_settled sample left the session open (abort false), and the page's cancel ends it",
      lambda: e6W.get("abort") is False and st_c6W == 200 and c6W.get("cancelled") is True and cs._session is None,
      lambda: json.dumps({"abort": e6W.get("abort"), "cancel": c6W})[:300])
check("axes: a focus sweep whose sharpness swings between frames is not_settled (what sharpness, a spread over the mean above"
      " SHARP_SETTLE_REL), and the run stops there",
      lambda: e6W["reason"] == "not_settled" and e6W["detail"]["what"] == "sharpness" and e6W["detail"]["tol"] == cs.SHARP_SETTLE_REL
      and e6W["detail"]["spread"] > cs.SHARP_SETTLE_REL,
      lambda: json.dumps(e6W)[:300])
check("_sharp_spread: peak-to-peak over the mean (10 / 105 for 100 and 110), 0 for a still tip, and never settled (inf) for a mean"
      " that is not positive, no frames, or a NaN",
      lambda: abs(cs._sharp_spread([{"sharpness": 100.0}, {"sharpness": 110.0}]) - 10.0 / 105.0) < 1e-12
      and cs._sharp_spread([{"sharpness": 50.0}, {"sharpness": 50.0}]) == 0.0
      and cs._sharp_spread([{"sharpness": 0.0}, {"sharpness": 0.0}]) == float("inf") and cs._sharp_spread([]) == float("inf")
      and cs._sharp_spread([{"sharpness": float("nan")}, {"sharpness": 5.0}]) == float("inf"))

# The tip's radius on an angle view: 30 % bigger than at the first view is tip_not_found (radius); the same size is accepted.
s_rad = vsess.open_session("axes", {"nozzles": [1]}, dict(rig6A.status(), z_heights=dict(rig6A.status()["z_heights"], z_1=600)),
                           SEED6, {"bottom_map": {"id": ridB, "kind": "bottom_map", "verified": True, "result": {"J": J_B.tolist()},
                                                  "camera": {"cam": "bottom"}, "image": {"w": BW, "h": BH}}})


def tip_img(od):
    return vs.render_scene(BW, BH, J_B, TIP_REF, vs.tip_shapes(np.zeros(2), od=od, bore=0.15, level=180.0),
                           bg=30.0, noise=2.0, blur=0.8, ss=2, seed=11)


m_nom = vsess.measure_tip(tip_img(0.40), near=TIP_REF, search_px=60.0, nozzle=1)
s_rad.loc[1] = (m_nom["u"], m_nom["v"], m_nom["r_px"])
i_ang = next(k for k, op in enumerate(s_rad.steps) if op.get("stage") == "angle")
r_same = s_rad.measure_one(i_ang, tip_img(0.40))
r_big = s_rad.measure_one(i_ang, tip_img(0.52))
check("axes: an angle view whose tip is 30 % bigger than at the first view is tip_not_found (why radius); one of the same size is"
      " accepted",
      lambda: r_same["ok"] is True and r_big["ok"] is False and r_big["reason"] == "tip_not_found" and r_big["detail"]["why"] == "radius"
      and r_big["detail"]["r_px"] / r_big["detail"]["r0_px"] > 1.25,
      lambda: json.dumps({"same": r_same.get("ok"), "big": r_big})[:300])

# A begin with no z_pulses_per_mm: the depth in mm is not known, so axes, the tip grid and the plate (nozzle 1 down)
# refuse z_scale_unknown before anything is sent.
st_nz = dict(rig6A.status(), z_heights=dict(rig6A.status()["z_heights"], z_1=600))
st_nz.pop("z_cfg")
st_e1, e_1 = v2("POST", "/api/v2/session/begin", {"kind": "axes", "params": {}, "status": st_nz, "calib": SEED6})
st_e2, e_2 = v2("POST", "/api/v2/session/begin", {"kind": "tipgrid", "params": {"nozzle": 1}, "status": st_nz, "calib": None})
st_e3, e_3 = v2("POST", "/api/v2/session/begin", {"kind": "plate", "params": {}, "status": st_nz, "calib": None})
check("begin without z_pulses_per_mm: axes, tip grid and plate (nozzle 1 down) refuse z_scale_unknown, and no session is left open",
      lambda: st_e1 == 409 and e_1["reason"] == "z_scale_unknown" and st_e2 == 409 and e_2["reason"] == "z_scale_unknown"
      and st_e3 == 409 and e_3["reason"] == "z_scale_unknown" and cs._session is None,
      lambda: json.dumps([e_1, e_2, e_3])[:300])

# Begin refusals: nozzle 1 not lowered, no offsets sent, no bottom map.
rig6Q = rig6(206, z1=0.0)
st_q0, q60 = v2("POST", "/api/v2/session/begin", {"kind": "axes", "params": {}, "status": rig6Q.status(), "calib": SEED6})
rig6Q.z[1] = 6.0
st_q1, q61 = v2("POST", "/api/v2/session/begin", {"kind": "axes", "params": {}, "status": rig6Q.status(), "calib": None})
st_q2, q62 = v2("POST", "/api/v2/session/begin", {"kind": "axes", "params": {"focus_window_mm": [-1.0, 1.5]},
                                                  "status": rig6Q.status(), "calib": SEED6})
q63 = raised_status(lambda: vsess.open_session("axes", {}, rig6Q.status(), SEED6, {}))
q64 = raised_status(lambda: vsess.open_session("axes", {}, rig6Q.status(), SEED6,
                                               {"bottom_map": {"id": ridB, "kind": "bottom_map", "verified": False, "why": "hash"}}))
check("axes refused before it begins: nozzle 1 not lowered (ref_focus_not_set), no nozzle offsets sent (nozzle_no_offset),"
      " a window 1.5 mm deep (bad_request); no bottom map, or one that does not verify (409 no_bottom_map)",
      lambda: st_q0 == 409 and q60["reason"] == "ref_focus_not_set" and st_q1 == 409 and q61["reason"] == "nozzle_no_offset"
      and q61["detail"]["n"] == 3 and st_q2 == 400 and q62["reason"] == "bad_request" and q63 == 409 and q64 == 409
      and cs._session is None, lambda: json.dumps([q60, q61, q62])[:300])

# --- the planners, the limit check and the verdicts on their own ---------------------------
LIM = {"x_min_safe_mm": 20.0, "x_max_safe_mm": 660.0, "y_min_safe_mm": 20.0, "y_max_safe_mm": 500.0}
pp = vsess.plan_plate((300.0, 250.0), 1.0, 50.0)
boot = [(round(op["x"] - 300.0, 4), round(op["y"] - 250.0, 4)) for op in pp if op["op"] == "moveto"][:4]
check("plan_plate: bootstrap (0,0) measured where it stands, then (.3p,0) (0,.3p) (2,0) (0,2), a 5x5 serpentine at +-16,"
      " back to the start; 31 stops, 30 moves",
      pp[0]["op"] == "measure" and pp[0]["pose"] == 0 and boot == [(0.3, 0.0), (0.0, 0.3), (2.0, 0.0), (0.0, 2.0)]
      and sum(op["op"] == "measure" for op in pp) == 31 and sum(op["op"] == "moveto" for op in pp) == 30
      and (pp[-2]["x"], pp[-2]["y"]) == (300.0, 250.0) and within(pp, (300.0, 250.0), 16.0)
      and max(abs(op["x"] - 300.0) for op in pp if op["op"] == "moveto") == 16.0, str(boot))
check("plan_plate: a 20 mm plate keeps the gantry within a third of it (6.4 mm)",
      within(vsess.plan_plate((300.0, 250.0), 0.5, 20.0), (300.0, 250.0), 6.4) and vsess.plate_half_span(20.0) == 6.4)
pr90 = vsess.plan_plate((300.0, 250.0), 1.0, 50.0, A_est=vs.rot(37.0) @ np.diag([1.002, -0.999]))
check("plan_plate with A_est (plate at 37 deg, mirrored): the grid is square on the plate and still within +-16 mm",
      within(pr90, (300.0, 250.0), 16.0) and sum(op["op"] == "measure" for op in pr90) == 31)
pt = vsess.plan_tip_grid((300.0, 250.0), None, BW, BH)
check("plan_tip_grid: (0,0) measured where it stands, (0.1,0) (0,0.1), a 5x5 serpentine at +-2, then back to the start;"
      " 28 stops",
      sum(op["op"] == "measure" for op in pt) == 28 and pt[-1]["op"] == "moveto" and (pt[-1]["x"], pt[-1]["y"]) == (300.0, 250.0)
      and within(pt, (300.0, 250.0), 2.0) and pt[0]["op"] == "measure" and (pt[1]["x"], pt[3]["y"]) == (300.1, 250.1))
ok_plan = [{"op": "moveto", "x": 21.0, "y": 499.0, "i": 0}, {"op": "measure", "i": 1}]
bad_plan = ok_plan + [{"op": "moveto", "x": 19.95, "y": 250.0, "i": 2}, {"op": "moveto", "x": 300.0, "y": 503.31, "i": 3}]
cpl = vsess.check_plan_limits(bad_plan, LIM, (100.0, 250.0))
check("check_plan_limits: inside -> None; outside -> the first step (1-based), its target, and the shift d that fixes all",
      vsess.check_plan_limits(ok_plan, LIM, (100.0, 250.0)) is None and cpl["reason"] == "plan_outside_limits"
      and cpl["detail"]["k"] == 3 and cpl["detail"]["x"] == 19.95 and cpl["detail"]["d"] == 3.4
      and vsess.check_plan_limits(bad_plan, LIM, (100.0, 250.0), from_index=4) is None, json.dumps(cpl))
check("check_plan_limits refuses, never passes: no limits, no start, a target that is not a number",
      vsess.check_plan_limits(ok_plan, {}, (100.0, 250.0))["detail"]["why"] == "no_limits"
      and vsess.check_plan_limits(ok_plan, LIM, (None, 1.0))["detail"]["why"] == "no_start"
      and vsess.check_plan_limits([{"op": "moveto", "x": "100", "y": 250.0, "i": 0}], LIM, (100.0, 250.0))["detail"]["why"] == "not_a_number"
      and vsess.check_plan_limits([{"op": "moveto", "x": float("nan"), "y": 250.0, "i": 0}], LIM, (100.0, 250.0))["detail"]["why"] == "not_a_number")

TP = {"intrinsic_rms_um": 1.0, "intrinsic_max_um": 5.0, "gantry_rms_um": 4.0, "n_poses": 31, "dots_per_pose_min": 52,
      "lens_dots": 2100, "hull_frac": 0.87, "repeat_um": 1.6}
vl = lambda kind, res: vsess.verdict_for(kind, res)["level"]      # noqa: E731
check("verdict top_plate: ok at the limits (DOTS_MIN dots at the fewest stop, back at the start within 10 um), warn up to"
      " 2x (half, for counts and the hull), fail beyond or when a figure is missing",
      vl("top_plate", TP) == "ok" and vsess.DOTS_MIN == 9
      and vl("top_plate", dict(TP, intrinsic_rms_um=2.0, n_poses=20, dots_per_pose_min=9, hull_frac=0.40, repeat_um=10.0)) == "ok"
      and vl("top_plate", dict(TP, intrinsic_rms_um=3.9)) == "warn" and vl("top_plate", dict(TP, dots_per_pose_min=5)) == "warn"
      and vl("top_plate", dict(TP, hull_frac=0.25)) == "warn" and vl("top_plate", dict(TP, repeat_um=19.5)) == "warn"
      and vl("top_plate", dict(TP, gantry_rms_um=20.5)) == "fail" and vl("top_plate", dict(TP, n_poses=9)) == "fail"
      and vl("top_plate", dict(TP, dots_per_pose_min=4)) == "fail" and vl("top_plate", dict(TP, hull_frac=0.19)) == "fail"
      and vl("top_plate", dict(TP, repeat_um=20.5)) == "fail" and vl("top_plate", dict(TP, repeat_um=None)) == "fail"
      and vl("top_plate", dict(TP, intrinsic_max_um=None)) == "fail")
TP_OLD = {k: v for k, v in TP.items() if k not in ("dots_per_pose_min", "lens_dots", "hull_frac", "repeat_um")}
check("verdict top_plate: a 9 x 9 plate's 81 dots at a stop is no shortfall (no median-per-stop gate); the lens dots are"
      " reported, not graded - 20 stops of 9 dots already make 161, the cubic's 100 - and a result without the per-stop"
      " minimum, the hull or the return to the start (made before they existed) fails",
      vl("top_plate", dict(TP, dots_per_pose_median=72)) == "ok" and vl("top_plate", dict(TP, lens_dots=1)) == "ok"
      and not {"dots_per_pose_median", "lens_dots"} & {c["id"] for c in vsess.verdict_for("top_plate", TP)["checks"]}
      and cs.vcore._lens_dots([vsess.DOTS_MIN] * 20) == 161 and cs.vcore.choose_degree(161, 0.40) == 3
      and vl("top_plate", dict(TP_OLD, dots_per_pose_median=1273)) == "fail")
BM = {"rms_px": 0.2, "max_px": 0.8, "n": 28, "n_distinct": 27, "um_per_px": 29.2}
check("verdict bottom_map: rms <= 0.3 px, max <= 1 px, 20 stops at different places; warn up to 2x; fit_residual's detail in um",
      vl("bottom_map", BM) == "ok" and vl("bottom_map", dict(BM, rms_px=0.5)) == "warn" and vl("bottom_map", dict(BM, max_px=2.5)) == "fail"
      and vsess.residual_detail(vsess.verdict_for("bottom_map", dict(BM, rms_px=0.5)), dict(BM, rms_px=0.5))["x"] == 14.6
      and vsess.residual_detail(vsess.verdict_for("bottom_map", BM), BM) is None)
check("verdict bottom_map: 28 measurements at 3 places (a grid shrunk to its start) fail, however many there were",
      vl("bottom_map", dict(BM, n=28, n_distinct=3)) == "fail" and vl("bottom_map", dict(BM, n_distinct=12)) == "warn")
rd_cnt = vsess.residual_detail(vsess.verdict_for("top_plate", dict(TP, dots_per_pose_min=6)), {})
rd_um = vsess.residual_detail(vsess.verdict_for("top_plate", dict(TP, intrinsic_rms_um=3.0, dots_per_pose_min=6)), {})
rd_px = vsess.residual_detail(vsess.verdict_for("bottom_map", dict(BM, rms_px=0.5)), {})
rd_hull = vsess.residual_detail(vsess.verdict_for("top_plate", dict(TP, hull_frac=0.3)), {})
rd_rep = vsess.residual_detail(vsess.verdict_for("top_plate", dict(TP, repeat_um=30.0)), {})
rd_rep2 = vsess.residual_detail(vsess.verdict_for("top_plate", dict(TP, repeat_um=30.0, intrinsic_rms_um=3.0)), {})
check("fit_residual's x / lim (section 7's 'x um ... lim um') only for a residual: a count, hull or return-to-start"
      " shortfall leaves them None and says what fell short (value, limit, unit, fa); a residual comes first, a plate that"
      " slipped is no fit residual even at fail; a px figure with no scale is not converted",
      lambda: rd_cnt["check"] == "dots_per_pose_min" and rd_cnt["x"] is None and rd_cnt["lim"] is None and rd_cnt["unit"] == "count"
      and rd_cnt["value"] == 6 and rd_cnt["limit"] == 9 and rd_cnt["fa"]
      and (rd_um["check"], rd_um["x"], rd_um["lim"]) == ("intrinsic_rms_um", 3.0, 2.0)
      and (rd_hull["check"], rd_hull["unit"], rd_hull["value"], rd_hull["limit"]) == ("hull_frac", "ratio", 0.3, 0.4)
      and rd_hull["x"] is None and rd_hull["lim"] is None and rd_hull["fa"]
      and (rd_rep["check"], rd_rep["level"], rd_rep["unit"], rd_rep["value"], rd_rep["limit"]) == ("repeat_um", "fail", "um", 30.0, 10.0)
      and rd_rep["x"] is None and rd_rep["lim"] is None and rd_rep["fa"]
      and (rd_rep2["check"], rd_rep2["level"]) == ("repeat_um", "fail")
      and rd_px["check"] == "rms_px" and rd_px["x"] is None and rd_px["value"] == 0.5,
      json.dumps([rd_cnt, rd_um, rd_px, rd_hull, rd_rep, rd_rep2]))
# A measured nozzle's result as nozzle_axis gives it: a circle, and the tip moved 12 um across its views.
TURN = {"fit": "circle", "tip_spread_um": 12.0}
NA = {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8), "5": {"skipped": "nozzle_unhomed"}}}
check("verdict nozzle_axes: circle rms <= 5 um (warn <= 10), >= 6 angles, skipped nozzles not graded, none measured fails",
      vl("nozzle_axes", NA) == "ok" and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=7.0, n_angles=8)}}) == "warn"
      and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=5)}}) == "fail"
      and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=11.0, n_angles=8)}}) == "fail"
      and vl("nozzle_axes", {"nozzles": {"5": {"skipped": "nozzle_unhomed"}}}) == "fail")
# r_turned_<n> (commit C6 review): a measured nozzle must have moved AXES_TURN_FLOOR_UM across its views
# and describe a circle; a nozzle skipped for r_not_turned fails its own check and is not graded otherwise.
NT = {"skipped": "r_not_turned", "fit": "mean", "tip_spread_um": 0.8, "floor_um": vsess.AXES_TURN_FLOOR_UM}
vt = vsess.verdict_for("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8), "3": NT,
                                                   "4": {"skipped": "focus_not_found"}}})
check("verdict nozzle_axes: r_turned_1 ok (12 um, circle), r_turned_3 fails for a tip that did not turn, a focus skip is not"
      " checked for R, and the floor is 3 um",
      vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8), "3": NT}}) == "fail"
      and {c["id"]: c["level"] for c in vt["checks"]} == {"r_turned_1": "ok", "axis_rms_um_1": "ok", "angles_1": "ok",
                                                          "r_turned_3": "fail"}
      and vt["level"] == "fail" and vsess.AXES_TURN_FLOOR_UM == 3.0
      and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8, tip_spread_um=2.99)}}) == "fail"
      and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8, tip_spread_um=3.0)}}) == "ok"
      and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8, fit="mean")}}) == "fail"
      and vl("nozzle_axes", {"nozzles": {"1": dict(TURN, rms_um=3.0, n_angles=8, tip_spread_um=None)}}) == "fail")
check("fit_residual's x and lim are never a r_turned check's: its value is a spread, not a residual of a fit",
      vsess.residual_detail(vt, {}) is not None and vsess.residual_detail(vt, {})["check"] == "r_turned_3"
      and vsess.residual_detail(vt, {})["x"] is None and vsess.residual_detail(vt, {})["lim"] is None)
RC = {"k_r": -17.81, "angle_rms_deg": 0.4, "closure_deg": 0.6}
check("verdict r_cal: rms <= 1 deg, closure <= 2 deg, 0.5 <= |k_R|/17.778 <= 2, else warn; r_not_turned fails; unknown kind fails",
      vl("r_cal", RC) == "ok" and vl("r_cal", dict(RC, closure_deg=-2.5)) == "warn" and vl("r_cal", dict(RC, k_r=40.0)) == "warn"
      and vl("r_cal", {"reason": "r_not_turned", "k_r": None}) == "fail" and vl("tipgrid", {}) == "fail")

st_mm = vsess.Store(tempfile.mkdtemp(prefix="vcal-store-"))
check("Store: an empty store has nothing active and no history; a record that is not there is 404, a bad id 400",
      lambda: st_mm.active() == {} and st_mm.history() == [] and raised_status(lambda: st_mm.get("top_plate-0123456789abcdef")) == 404
      and raised_status(lambda: st_mm.get("../x")) == 400)
with open(st_mm.active_path, "w") as f:
    f.write(json.dumps({"top_plate": "bottom_map-0123456789abcdef"}))
check("Store: an active.json pointing a kind at another kind's record is unreadable (500), not 'no calibration'",
      lambda: raised_status(st_mm.active) == 500)
shutil.rmtree(st_mm.root, ignore_errors=True)

empty = vs.render_scene(BW, BH, J_B, TIP_REF, [], bg=30.0, noise=2.0, blur=0.8, ss=2, seed=5)
m_empty, m_tip = vsess.measure_tip(empty), vsess.measure_tip(BOTTOM_FRAMES[0])
check("measure_tip: a frame with no tip is tip_not_found (why flat: nothing in the window could pass the contrast gate), and detect_tip"
      " itself no longer fits a circle to its noise - it applies the gate to every candidate; a real tip passes with tens of noise sigmas",
      lambda: cs.vcore.detect_tip(empty) is None and m_empty["ok"] is False
      and m_empty["detail"]["why"] == "flat" and m_empty["detail"]["n"] == 1 and "cands" not in m_empty["detail"]
      and m_tip["ok"] and m_tip["contrast"] > 20 * m_tip["noise"],
      lambda: "%s / %s" % (json.dumps(m_empty), m_tip.get("contrast")))
t_one = cs._tip_one(empty, None, None)
check("_tip_one: a frame with no tip says why (the monitor's and the tip check's frame path), not an empty detail",
      lambda: t_one["ok"] is False and t_one["reason"] == "tip_not_found" and t_one["detail"]["why"] == "flat"
      and cs._tip_one(BOTTOM_FRAMES[0], None, None)["ok"] is True, lambda: json.dumps(t_one)[:200])

IOF = [(None, "nozzle_1"), ({}, "nozzle_1"), ({"offset_frame": "nozzle_1"}, "nozzle_1"),
       ({"offset_frame": "top_camera_legacy"}, "top_camera_legacy"), ({"offset_frame": ""}, "nozzle_1"),
       ({"top_link": {"x_mm": 1.0}}, "nozzle_1"),
       ({"nozzles": {"1": {"offset_source": "imprint 2026-09", "offset_x_mm": 31.2, "offset_y_mm": -4.1}}}, "top_camera_legacy"),
       ({"top_link": None, "nozzles": {"1": {"offset_source": "imprint", "offset_x_mm": 31.2, "offset_y_mm": 0}}}, "top_camera_legacy"),
       ({"nozzles": {"1": {"offset_source": "Imprint", "offset_x_mm": 31.2, "offset_y_mm": -4.1}}}, "nozzle_1"),
       ({"nozzles": {"1": {"offset_source": "imprint", "offset_x_mm": 0, "offset_y_mm": 0.0}}}, "nozzle_1"),
       ({"nozzles": {"1": {"offset_source": "imprint", "offset_x_mm": 1200.0, "offset_y_mm": 1.0}}}, "nozzle_1"),
       ({"nozzles": {"1": {"offset_source": "imprint", "offset_x_mm": "31.2", "offset_y_mm": 1.0}}}, "nozzle_1"),
       ({"nozzles": {"1": {"offset_source": "imprint", "offset_x_mm": True, "offset_y_mm": 1.0}}}, "nozzle_1"),
       ({"nozzles": {"1": {"offset_source": "factory", "offset_x_mm": 31.2, "offset_y_mm": 1.0}}}, "nozzle_1")]
bad_iof = [(c, e, vsess.infer_offset_frame(c)) for c, e in IOF if vsess.infer_offset_frame(c) != e]
check("infer_offset_frame follows webui-server.ps1 Get-CalibFrame case for case", not bad_iof, json.dumps(bad_iof)[:300])

# --- C7: a part on the nozzle (commit C7), through camera_service on FakeRig parts ---------------
# The rig's R scale is -17.81 steps per degree, signed: the factory figure (+17.778) is not the truth
# here, so a correction that trusts it turns the wrong way and part_verify says so. A 0201 is set on
# nozzle 1 at its focus less 0.23 mm, seen through the mirrored bottom camera (J_B, the active map
# ridB). The calibration is the page's nozzle file: the bottom camera centre at the rig's start pose
# (300, 250), nozzle 1 calibrated at 6.0 mm, nozzle 3's seed a few tenths of a mm off the rig's truth.
K7 = -17.81
CALIB7 = {"offset_frame": "nozzle_1", "bottom_camera_center": {"x_mm": 300.0, "y_mm": 250.0, "set_by_operator": True},
          "nozzles": {"1": {"offset_x_mm": 0.0, "offset_y_mm": 0.0, "focus_z_steps": 600, "calibrated": True},
                      "3": {"offset_x_mm": -30.3, "offset_y_mm": 0.2, "focus_z_steps": 620, "calibrated": True}}}
vc = cs.vcore
CONTRACT = json.load(open(os.path.join(ROOT, "scripts", "sim", "part_session_contract.json"), encoding="utf-8"))


def rig7(seed, v0=(0.10, -0.06), theta0=12.0, k=K7, z1=6.0, slip=None, tomb=False):
    rig = vs.FakeRig(pose_noise_mm=0.001, seed=seed)
    rig.set_bottom(BW, BH, J_B, C_BOT, offsets={1: (0.0, 0.0), 3: (-30.02, 0.013)}, focus_mm={1: 6.0, 3: 6.2},
                   depth_mm=0.15, runout_mm=None, defocus_px_per_mm=0.0, k_r=k)
    rig.z[1] = z1               # nozzle 1 believed down at its focus: the plan raises it first
    rig.set_part(1, v0_mm=v0, theta0_deg=theta0, T_mm=0.23, tombstone=tomb, slip=slip)
    return rig


def conforms(val, spec, path="$"):
    """Whether a JSON value has the shape the contract gives (see its notation). Returns a list of
    the places it does not, empty when it conforms."""
    if isinstance(spec, dict) and "enum" in spec:
        return [] if val in spec["enum"] else ["%s: %r not in %s" % (path, val, spec["enum"])]
    if isinstance(spec, dict) and "list_of" in spec:
        if not isinstance(val, list):
            return ["%s: not a list" % path]
        return [p for k, item in enumerate(val) for p in conforms(item, spec["list_of"], "%s[%d]" % (path, k))]
    if isinstance(spec, dict):
        if not isinstance(val, dict):
            return ["%s: not an object" % path]
        out = []
        for key, sub in spec.items():
            if key not in val:
                out.append("%s: missing %s" % (path, key))
            else:
                out += conforms(val[key], sub, path + "." + key)
        return out
    if spec == "any":
        return []
    names = spec.split("|")

    def one(name):
        if name == "int":
            return isinstance(val, int) and not isinstance(val, bool)
        if name == "number":
            return isinstance(val, (int, float)) and not isinstance(val, bool) and math.isfinite(val)
        if name == "str":
            return isinstance(val, str)
        if name == "bool":
            return isinstance(val, bool)
        if name == "null":
            return val is None
        if name == "list":
            return isinstance(val, list)
        if name == "object":
            return isinstance(val, dict)
        raise KeyError(name)

    if any(one(nm) for nm in names):
        return []
    return ["%s: %r is not %s" % (path, val, spec)]


CONTRACT_FAILS = []


def contract_check(label, val, spec):
    bad = conforms(val, spec)
    CONTRACT_FAILS.extend(bad)
    return not bad


def pick_rows(rid=None):
    return [r for r in cs._read_records(limit=10000) if r.get("kind") in ("pick_verify", "pick_reject")]


# Before any measured R scale: the page-free server executor is refused for want of one.
check("C7 precondition: no verified r_cal record is active yet", lambda: "r_cal" not in cs._verified_active(),
      lambda: json.dumps(list(cs._verified_active().keys())))
rigS0 = rig7(711)
st, sS0 = v2("POST", "/api/v2/session/begin", {"kind": "part", "status": rigS0.status(), "calib": CALIB7,
                                              "params": {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server",
                                                         "run": {"run_uid": "RUN-711", "ref": "R12", "board": "2",
                                                                 "feeder": "17", "attempt": 1}}})
check("part, executor server, no measured R scale -> 409 r_cal_missing, nothing begun",
      lambda: st == 409 and sS0["reason"] == "r_cal_missing" and sS0["abort"] is False and cs._session is None
      and contract_check("refusal", sS0, CONTRACT["begin"]["answer_refused"]), lambda: json.dumps(sS0)[:300])
st, sS1 = v2("POST", "/api/v2/session/begin", {"kind": "part", "status": rigS0.status(), "calib": CALIB7,
                                              "params": {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server"}})
check("part, executor server, no run context -> 400 bad_request naming params.run",
      lambda: st == 400 and sS1["reason"] == "bad_request" and sS1["detail"]["param"] == "params.run" and cs._session is None,
      lambda: json.dumps(sS1)[:300])
st, sS2 = v2("POST", "/api/v2/session/begin", {"kind": "part", "status": rigS0.status(), "calib": CALIB7,
                                              "params": {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server",
                                                         "run": {"run_uid": "RUN-x", "ref": "R12", "board": "2", "feeder": "17", "attempt": 0}}})
check("part, executor server, attempt 0 -> 400 bad_request naming params.run.attempt",
      lambda: st == 400 and sS2["reason"] == "bad_request" and sS2["detail"]["param"] == "params.run.attempt", lambda: json.dumps(sS2)[:200])
st, sS3 = v2("POST", "/api/v2/session/begin", {"kind": "part", "status": rigS0.status(), "calib": CALIB7,
                                              "params": {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "robot"}})
check("part, an executor the service does not know -> 400 bad_request naming params.executor",
      lambda: st == 400 and sS3["detail"]["param"] == "params.executor", lambda: json.dumps(sS3)[:200])

# A part with executor page (no measured R scale yet: the factory figure, flagged k_r_assumed).
rigP = rig7(701)
rigP.start(rig_publish)
runP = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigP, calib=CALIB7)
rigP.stop()
stB, bP = runP["begin"]
check("part (page, no measured R scale): begin ok, disposition evidence, no ask op, steps numbered, nozzle 1 kept down",
      lambda: stB == 200 and bP.get("disposition") == "evidence" and bP.get("executor") == "page" and bP["record_kind"] is None
      and not any(op["op"] == "ask" for op in bP["steps"]) and numbered(runP["steps"]) and bP["envelope"]["nozzle_down"] == 1
      and contract_check("begin", bP, CONTRACT["begin"]["answer_ok"]),
      lambda: json.dumps(bP)[:300])
check("part: the plan lowers nozzle 1 to focus less T (5.77 mm), 0 first, and turns R +S90 (1600 steps, factory) twice",
      lambda: [op["mm"] for op in runP["steps"] if op["op"] == "z"] == [0.0, 5.77]
      and [op["steps"] for op in runP["steps"] if op["op"] == "r"] == [1600, 1600]
      and sum(op["op"] == "measure" for op in runP["steps"]) == 3, lambda: json.dumps([op for op in runP["steps"] if op["op"] in "zr"])[:300])
check("part: every sample answer carries frame_ts - one entry per frame, with seq, frame_num, host_ts and age",
      lambda: len(runP["samples"]) == 3 and all(st_ == 200 and r.get("ok") and len(r["frame_ts"]) == r["frames"] == 3
                                               and all(set(f) == {"seq", "frame_num", "host_ts", "age_ms"} for f in r["frame_ts"])
                                               and all(contract_check("sample", r, CONTRACT["sample"]["answer_ok"]) for _ in [0])
                                               for st_, r in runP["samples"]), lambda: json.dumps(runP["samples"][0][1])[:300])
stF, fP = runP["end"] or (None, {})
resP = fP.get("result", {})
check("part (page): ok, recovers v within 5 um and theta within 1 deg, sigma under the gate, not off-axis",
      lambda: stF == 200 and fP.get("verdict") == "ok" and fP.get("reason") is None
      and float(np.hypot(*(np.asarray(resP["v_mm"]) - np.array([-0.10, 0.06])))) < 0.005
      and abs(vc.wrap(resP["theta_meas_deg"] - (12.0 + 2 * 1600 / K7), 180.0)) < 1.0 and resP["sigma_um"] < vc.SIGMA_V_MAX_UM,
      lambda: json.dumps(fP)[:400])
check("part (page): the answer names the verdict, the correction and the evidence ids; contract holds",
      lambda: contract_check("finish", fP, CONTRACT["finish"]["part"]) and fP["r_steps"] == resP["correction"]["r_steps"]
      and fP["evidence_ids"]["record"].startswith("pick_verify-") and len(fP["evidence_ids"]["images"]) == 3,
      lambda: json.dumps(fP)[:300] + " " + "; ".join(CONTRACT_FAILS[-3:]))
check("part (page): k_R is the factory figure and says so (k_r_assumed); no measured figure to compare with",
      lambda: resP["k_r_assumed"] is True and resP["k_r"] == vc.K_R_DEFAULT and resP["scale_source"] == "gantry_commanded"
      and resP["correction_default"] is None,
      lambda: json.dumps({k: resP.get(k) for k in ("k_r", "k_r_assumed", "correction_default")}))
rowsP = [r for r in pick_rows() if r.get("evidence_id") == fP["evidence_ids"]["record"]]
rowP = rowsP[0] if rowsP else {}
check("part (page): one pick_verify row, the three crops in the store, no scale_verified and no microns in the row",
      lambda: len(rowsP) == 1 and rowP["outcome"] == "ok" and rowP["kind"] == "pick_verify" and len(rowP["crops"]) == 3
      and rowP["image"] == rowP["crops"][1] and all(os.path.exists(cs._image_path(d)) for d in rowP["crops"])
      and "scale_verified" not in rowP and "microns_per_pixel" not in rowP and rowP["scale_source"] == "gantry_commanded"
      and "refdes" not in rowP and rowP["nozzle"] == "1" and rowP["pick"]["calibration"]["bottom_map"] == ridB
      and rowP["pick"]["calibration"]["r_cal"] is None,
      lambda: json.dumps({k: rowP.get(k) for k in ("kind", "outcome", "crops", "scale_source")})[:300])
check("part (page): the crops are cut round the part and are JPEG bytes",
      lambda: all(open(cs._image_path(d), "rb").read(2) == b"\xff\xd8" for d in rowP.get("crops", []))
      and all(v["crop"]["w"] > 0 and v["crop"]["h"] > 0 for v in rowP["pick"]["views"]), lambda: "")

# part_turns on the same rig: the part is still on nozzle 1. The R scale and its sign, measured.
stT, sT = v2("POST", "/api/v2/session/begin", {"kind": "part_turns", "params": {"nozzle": 1, "pkg": "0201"},
                                              "status": rigP.status(), "calib": CALIB7})
check("part_turns begins with disposition record and record kind r_cal", lambda: stT == 200 and sT["disposition"] == "record"
      and sT["record_kind"] == "r_cal" and sT["executor"] is None, lambda: json.dumps(sT)[:200])
v2("POST", "/api/v2/session/%s/cancel" % sT["session_id"])   # the probe ends here; play() begins its own
rigP.start(rig_publish)
runT = play("part_turns", {"nozzle": 1, "pkg": "0201"}, rigP, calib=CALIB7)
rigP.stop()
stTF, fT = runT["end"] or (None, {})
resT = fT.get("result", {})
rcal_id = fT.get("record_id")
check("part_turns: the k_R it measures is the rig's, sign and within 0.5 %, angle rms under 1 deg, closure under 2 deg",
      lambda: stTF == 200 and fT["ok"] and fT["activated"] is True and resT["k_r"] < 0
      and abs(resT["k_r"] / K7 - 1.0) < 0.005 and resT["angle_rms_deg"] <= 1.0 and abs(resT["closure_deg"]) <= 2.0
      and fT["verdict"]["level"] == "ok", lambda: json.dumps(fT)[:400])
check("part_turns: centre repeatability at the closure view is recorded, and the answer holds the contract",
      lambda: resT["centre_repeat_um"] < 5.0 and contract_check("finish", fT, CONTRACT["finish"]["part_turns"]),
      lambda: "%s %s" % (resT.get("centre_repeat_um"), "; ".join(CONTRACT_FAILS[-2:])))
check("part_turns: 8 angle views and the closure, 7 turns of 800 and 5600 back (net 0)",
      lambda: [op["steps"] for op in runT["steps"] if op["op"] == "r"] == [800] * 7 + [-5600]
      and sum(op["op"] == "measure" for op in runT["steps"]) == 9, lambda: "")
st_, act_ = v2("GET", "/api/v2/cal/active")
check("part_turns: the r_cal record is active, and it verifies", lambda: (act_.get("r_cal") or {}).get("id") == rcal_id
      and act_["r_cal"]["verified"] is True and cs._verified_active()["r_cal"]["id"] == rcal_id,
      lambda: json.dumps(act_)[:200])

# The part again, with the measured R scale: server executor now allowed, S90 from the measurement,
# and the correction turns the right way.
rigP.start(rig_publish)
runQ = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server",
                     "run": {"run_uid": "RUN-7", "ref": "R12", "board": "2", "feeder": "17", "attempt": 1}}, rigP, calib=CALIB7)
rigP.stop()
stQ, bQ = runQ["begin"]
check("part (server, measured R scale): begins; no ask op at all; S90 is round(90 x 17.81) = 1603",
      lambda: stQ == 200 and bQ["executor"] == "server" and not any(op["op"] == "ask" for op in bQ["steps"])
      and [op["steps"] for op in runQ["steps"] if op["op"] == "r"] == [1603, 1603], lambda: json.dumps(bQ)[:200])
stQF, fQ = runQ["end"] or (None, {})
resQ = fQ.get("result", {})
check("part (server): verdict ok, the correction turns the part to the target within 0.1 deg, k_r measured (not assumed)",
      lambda: stQF == 200 and fQ["verdict"] == "ok" and resQ["k_r_assumed"] is False and resQ["k_r"] == resT["k_r"]
      and resQ["rotate_deg"] > 0 and resQ["rotate_deg_actual"] > 0 and resQ["r_steps"] < 0
      and abs(vc.wrap(resQ["theta_meas_deg"] + resQ["rotate_deg_actual"] - 22.0, 180.0)) < 0.1,
      lambda: json.dumps({k: resQ.get(k) for k in ("k_r", "k_r_assumed", "r_steps", "theta_meas_deg", "rotate_deg_actual")}))
rowsQ = [r for r in pick_rows() if r.get("evidence_id") == fQ["evidence_ids"]["record"]]
rowQ = rowsQ[0] if rowsQ else {}
check("part (server): the evidence row names its run - refdes, feeder, board, run_uid, attempt - and the r_cal it used",
      lambda: rowQ.get("refdes") == "R12" and rowQ.get("feeder") == "17" and rowQ.get("board") == "2"
      and rowQ.get("run_uid") == "RUN-7" and rowQ.get("attempt") == 1 and rowQ["pick"]["calibration"]["r_cal"] == rcal_id
      and rowQ["pick"]["executor"] == "server" and rowQ["outcome"] == "ok", lambda: json.dumps(rowQ)[:300])

# part_verify: R by the correction, the gantry by gantry_add and back; reports only.
rigP.start(rig_publish)
PV_KEYS = ("nozzle", "pkg", "g0", "gantry_add_mm", "axis_mm", "v_mm", "target_deg", "r_steps",
           "rotate_deg_actual", "theta_meas_deg", "bottom_map_id", "datum_id",
           "k_r_assumed", "r_cal_id", "r_steps_at_check")     # C7 review: the check's R record and R base travel with it
PV = {k: resQ[k] for k in PV_KEYS}
PV["verdict"] = "ok"
runV = play("part_verify", {"part": PV}, rigP, calib=CALIB7)
rigP.stop()
stVB, bV = runV["begin"]
check("part_verify begins: report only, no ask, the R turn then the gantry move and back", lambda: stVB == 200 and bV["disposition"] == "report"
      and not any(op["op"] == "ask" for op in bV["steps"]) and [op["op"] for op in runV["steps"]][-1] == "moveto", lambda: json.dumps(bV)[:200])
stVF, fV = runV["end"] or (None, {})
resV = fV.get("result", {})
check("part_verify: the part is at the target within 1 deg after the turn, centre within 10 um of its prediction, and |m4 - a| under 5 um",
      lambda: stVF == 200 and fV["verdict"] == "report" and fV["reason"] is None and abs(resV["rotate_residual_deg"]) < 1.0
      and resV["centre_residual_um"] < 10.0 and resV["xy_residual_um"] < 5.0,
      lambda: json.dumps({k: resV.get(k) for k in ("rotate_residual_deg", "centre_residual_um", "xy_residual_um")}))
check("part_verify: the answer holds the contract, and nothing is stored (no record, no evidence row)",
      lambda: contract_check("finish", fV, CONTRACT["finish"]["part_verify"]) and fV.get("evidence_ids") is None
      and not [r for r in pick_rows() if r.get("kind") == "pick_verify" and (r.get("pick") or {}).get("session_id") == runV["sid"]],
      lambda: "; ".join(CONTRACT_FAILS[-2:]))
check("part_verify: the XY move is the gantry_add and no more: |gantry_add| under 0.4 mm",
      lambda: math.hypot(*resQ["gantry_add_mm"]) <= 0.4, lambda: "")

# The negatives: each refusal or verdict the plan names, through the service, and the evidence it leaves.
def first_r_index_after(run_steps, nth):
    rs = [op["i"] for op in run_steps if op["op"] == "r"]
    return rs[nth]


def drop_nth_r(nth):
    seen = [0]

    def hook(rig, op):
        if op["op"] == "r":
            seen[0] += 1
            if seen[0] == nth + 1:
                rig.drop = {op["i"]}
    return hook


rigD = rig7(721)
rigD.start(rig_publish)
runD = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigD, calib=CALIB7, hook=drop_nth_r(1))
rigD.stop()
stDF, fD = runD["end"]
rowsD = [r for r in pick_rows() if r.get("evidence_id") == (fD.get("evidence_ids") or {}).get("record")]
check("a dropped second R datagram: reject r_not_turned, a pick_reject row whose crops are kept",
      lambda: stDF == 200 and fD["verdict"] == "reject" and fD["reason"] == "r_not_turned" and cs._session is None
      and len(rowsD) == 1 and rowsD[0]["kind"] == "pick_reject" and rowsD[0]["outcome"] == "reject"
      and len(rowsD[0]["crops"]) == 3 and all(os.path.exists(cs._image_path(d)) for d in rowsD[0]["crops"]),
      lambda: json.dumps(fD)[:300])

rigL = rig7(731, slip=(1, (0.10, 0.0)))
rigL.start(rig_publish)
runL = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigL, calib=CALIB7)
rigL.stop()
stLF, fL = runL["end"]
check("a part that slid 0.1 mm between views: reject views_disagree, the sigma named",
      lambda: stLF == 200 and fL["verdict"] == "reject" and fL["reason"] == "views_disagree" and fL["sigma_um"] > vc.SIGMA_V_MAX_UM
      and fL["detail"].get("sigma_um") is not None, lambda: json.dumps(fL)[:300])

rigO = rig7(741, v0=(0.30, 0.0))
rigO.start(rig_publish)
runO = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigO, calib=CALIB7)
rigO.stop()
stOF, fO = runO["end"]
rowsO = [r for r in pick_rows() if r.get("evidence_id") == (fO.get("evidence_ids") or {}).get("record")]
check("off-axis 0.3 mm (0201 limit 0.25): reject off_axis, no correction, and the evidence says reject",
      lambda: stOF == 200 and fO["verdict"] == "reject" and fO["reason"] == "off_axis" and fO["r_steps"] is None
      and fO["detail"]["d"] == 0.3 and len(rowsO) == 1 and rowsO[0]["outcome"] == "reject" and rowsO[0]["kind"] == "pick_reject",
      lambda: json.dumps(fO)[:300])

# A tombstone on the page executor: the sample is refused with its reason.
rigT = rig7(751, tomb=True)
rigT.start(rig_publish)
runTb = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigT, calib=CALIB7)
rigT.stop()
stTb, rTb = runTb["end"] if runTb["end"] else (None, {})
sTb = runTb["samples"][-1] if runTb["samples"] else (None, {})
check("a tombstone (one terminal up): the sample refuses terminals_not_found, abort, and the session is gone",
      lambda: sTb[1].get("ok") is False and sTb[1]["reason"] == "terminals_not_found" and sTb[1]["abort"] is True
      and cs._session is None and contract_check("sample", sTb[1], CONTRACT["sample"]["answer_refused"]),
      lambda: json.dumps(sTb[1])[:300])

rigE = rig7(761)
rigE.clear_part(1)
rigE.start(rig_publish)
runE = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigE, calib=CALIB7)
rigE.stop()
sE = runE["samples"][-1] if runE["samples"] else (None, {})
check("no part on the nozzle: terminals_not_found, and the run stops with the reason",
      lambda: sE[1].get("reason") == "terminals_not_found" and sE[1].get("abort") is True and cs._session is None,
      lambda: json.dumps(sE[1])[:300])

# No bottom map: the active record taken away for one begin (the store itself is untouched).
_saved_va = cs._verified_active
cs._verified_active = lambda: {k: v for k, v in _saved_va().items() if k != "bottom_map"}
try:
    stNB, nbB = v2("POST", "/api/v2/session/begin", {"kind": "part", "params": {"nozzle": 1, "pkg": "0201", "target_deg": 10.0},
                                                    "status": rig7(771).status(), "calib": CALIB7})
finally:
    cs._verified_active = _saved_va
check("part without an active bottom map: 409 no_bottom_map, nothing begun",
      lambda: stNB == 409 and nbB["reason"] == "no_bottom_map" and cs._session is None, lambda: json.dumps(nbB)[:200])

# A server run that loses its r_cal (taken away for one begin): r_cal_missing, nothing begun.
_saved_va = cs._verified_active
cs._verified_active = lambda: {k: v for k, v in _saved_va().items() if k != "r_cal"}
try:
    stNR, nrB = v2("POST", "/api/v2/session/begin", {"kind": "part", "status": rig7(772).status(), "calib": CALIB7,
                                                    "params": {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server",
                                                               "run": {"run_uid": "RUN-772", "ref": "R1", "board": "1", "feeder": "2", "attempt": 1}}})
finally:
    cs._verified_active = _saved_va
check("server executor with no verified r_cal: r_cal_missing, and the page executor without one still begins",
      lambda: stNR == 409 and nrB["reason"] == "r_cal_missing" and cs._session is None
      and v2("POST", "/api/v2/session/begin", {"kind": "part", "status": rig7(773).status(), "calib": CALIB7,
                                              "params": {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}})[0] == 200
      and cs._session is not None and v2("POST", "/api/v2/session/%s/cancel" % cs._session.id)[0] == 200,
      lambda: json.dumps(nrB)[:200])

# A server run whose part fails on the tip ends with its reason, and asks nothing: the server executor
# has no ask steps to answer, so a part that is not seen ends the run.
rigSV = rig7(781, tomb=True)
rigSV.start(rig_publish)
runSV = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server",
                      "run": {"run_uid": "RUN-781", "ref": "R5", "board": "1", "feeder": "9", "attempt": 1}},
             rigSV, calib=CALIB7)
rigSV.stop()
sSV = runSV["samples"][-1] if runSV["samples"] else (None, {})
check("server run, a tombstone: no ask op in the plan, the sample refuses terminals_not_found with abort, the session is gone",
      lambda: not any(op["op"] == "ask" for op in runSV["steps"]) and runSV["begin"][0] == 200
      and sSV[1].get("reason") == "terminals_not_found" and sSV[1].get("abort") is True and cs._session is None,
      lambda: json.dumps(sSV[1])[:200])

# The skew bound: a target turned 90 deg from the pick is an ordinary placement when expected_deg says where the
# part was picked; without it the rotation bound refuses the same part.
rigK = rig7(791, theta0=12.0)
rigK.start(rig_publish)
runK = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 102.0, "expected_deg": 12.0}, rigK, calib=CALIB7)
rigK.stop()
stKF, fK = runK["end"] or (None, {})
check("expected_deg 12 with the target 102 (90 deg off the pick): skew 0 - ok, and the correction turns 90 deg",
      lambda: stKF == 200 and fK["verdict"] == "ok" and abs(abs(fK["result"]["rotate_deg"]) - 90.0) < 1.0
      and fK["result"]["bounds"]["detail"]["basis"] == "skew" and abs(fK["result"]["bounds"]["detail"]["a"]) < 1.0,
      lambda: json.dumps(fK)[:300])
rigK2 = rig7(792, theta0=12.0)
rigK2.start(rig_publish)
runK2 = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 102.0}, rigK2, calib=CALIB7)
rigK2.stop()
stKF2, fK2 = runK2["end"] or (None, {})
check("the same part with no expected_deg: angle_too_large (the rotation bound, as before C7)",
      lambda: stKF2 == 200 and fK2["verdict"] == "reject" and fK2["reason"] == "angle_too_large",
      lambda: json.dumps(fK2)[:300])

# part_verify refuses a move beyond its bound, and a part whose verdict is not ok.
PVbad = dict(PV, gantry_add_mm=[0.5, 0.0])
stPB, bPB = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": PVbad},
                                                "status": rigP.status(), "calib": CALIB7})
check("part_verify with a gantry move of 0.5 mm: 409 part_move_too_large (0.4 mm limit), nothing begun",
      lambda: stPB == 409 and bPB["reason"] == "part_move_too_large" and bPB["detail"]["why"] == "gantry" and cs._session is None,
      lambda: json.dumps(bPB)[:200])
stPN, bPN = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PV, verdict="reject")},
                                                "status": rigP.status(), "calib": CALIB7})
check("part_verify of a part that was not ok: 400 bad_request, why verdict_not_ok",
      lambda: stPN == 400 and bPN["detail"]["why"] == "verdict_not_ok", lambda: json.dumps(bPN)[:200])
stPM, bPM = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PV, g0=[1.0, 1.0])},
                                                "status": rigP.status(), "calib": CALIB7})
check("part_verify from another pose than the part's: 409 pose_mismatch, nothing moves",
      lambda: stPM == 409 and bPM["reason"] == "pose_mismatch" and cs._session is None, lambda: json.dumps(bPM)[:200])
# P1: the part check's DATUM EVENT travels with it. A Reset between the check and the turn lands in the same frame (the same datum_id), but it is
# a new datum event, and the turn is refused; a part result that carries no event is judged by datum_id as before (every PV above).
stPE, bPE = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PV, datum_event_id="ev-at-check")},
                                                "status": dict(rigP.status(), datum_event_id="ev-after-reset"), "calib": CALIB7})
check("part_verify with the check's datum event no longer in force (same datum_id): 409 pose_mismatch why datum, nothing moves",
      lambda: stPE == 409 and bPE["reason"] == "pose_mismatch" and bPE["detail"]["why"] == "datum" and cs._session is None, lambda: json.dumps(bPE)[:200])
stPF, bPF = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PV, datum_event_id="ev-at-check")},
                                                "status": dict(rigP.status(), datum_event_id="ev-at-check"), "calib": CALIB7})
if cs._session is not None:
    v2("POST", "/api/v2/session/%s/cancel" % cs._session.session_id)
check("part_verify with the check's datum event still in force is not refused for the datum (a later precondition, the R base, may still refuse it)",
      lambda: not (bPF.get("reason") == "pose_mismatch" and (bPF.get("detail") or {}).get("why") == "datum"),
      lambda: json.dumps(bPF)[:200])
if cs._session is not None:
    v2("POST", "/api/v2/session/%s/cancel" % bPF.get("session_id"))

# The pruning rule: a pick_reject's crops are protected, its ok neighbours are not. The store is
# content-addressed, so one file can be named by an ok row and a reject row alike; the placement
# used here is one whose views no reject shares (v0 and theta differ from every earlier part).
rigU = rig7(801, v0=(0.04, 0.07), theta0=9.0)
rigU.start(rig_publish)
runU = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigU, calib=CALIB7)
rigU.stop()
stUF, fU = runU["end"] or (None, {})
rowsU = [r for r in pick_rows() if r.get("evidence_id") == (fU.get("evidence_ids") or {}).get("record")]
protected_now = {d for r in cs._read_records(limit=1000000) if r.get("outcome") != "ok"
                 for d in [r.get("image")] + list(r.get("crops") or []) if d}
budget0 = cs.EVIDENCE_IMAGE_BUDGET_BYTES
cs.EVIDENCE_IMAGE_BUDGET_BYTES = 0
try:
    cs._prune_images()
finally:
    cs.EVIDENCE_IMAGE_BUDGET_BYTES = budget0
check("pruning keeps every crop of a pick_reject and removes the crops of an ok placement",
      lambda: stUF == 200 and fU["verdict"] == "ok" and len(rowsU) == 1 and not set(rowsU[0]["crops"]) & protected_now
      and all(os.path.exists(cs._image_path(d)) for d in rowsD[0]["crops"] + rowsO[0]["crops"])
      and not any(os.path.exists(cs._image_path(d)) for d in rowsU[0]["crops"]),
      lambda: json.dumps({"verdict": fU.get("verdict"), "rows": len(rowsU), "shared": sorted(set(rowsU[0]["crops"]) & protected_now) if rowsU else None})[:300])

# --- C7 review: each finding of the review, as a probe on the service ----------------------------
# S1: a correction the bounds refused is not in the answer's numbers; its evidence row keeps it.
check("S1: a correction the bounds refused (angle_too_large): no correction number in the answer's result or top level",
      lambda: fK2["verdict"] == "reject" and fK2["reason"] == "angle_too_large"
      and all(fK2["result"][k] is None for k in cs.PART_CORRECTION_KEYS)
      and all(fK2[k] is None for k in ("r_steps", "gantry_add_mm", "rotate_deg_actual")),
      lambda: json.dumps({k: fK2["result"].get(k) for k in cs.PART_CORRECTION_KEYS})[:300])
rowsK2 = [r for r in pick_rows() if r.get("evidence_id") == fK2["evidence_ids"]["record"]]
check("S1: the evidence row of that reject keeps the correction it was judged on, and its three crops",
      lambda: len(rowsK2) == 1 and rowsK2[0]["pick"]["correction"] is not None and rowsK2[0]["pick"]["r_steps"] is not None
      and len(rowsK2[0]["crops"]) == 3, lambda: json.dumps(rowsK2[0]["pick"].get("correction") if rowsK2 else None)[:200])

# S4: a check whose correction part_verify could not carry out is a reject, not ok. 0201 at 0.45 mm with the 0603
# limit of 0.5 mm: inside d_max, past part_verify's 0.4 mm gantry move. No correction is in the answer.
rigG = rig7(831, v0=(0.45, 0.0))
rigG.start(rig_publish)
runG = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0, "d_max_mm": 0.5}, rigG, calib=CALIB7)
rigG.stop()
stGF, fG = runG["end"] or (None, {})
rowsG = [r for r in pick_rows() if r.get("evidence_id") == (fG.get("evidence_ids") or {}).get("record")]
check("S4: 0.45 mm off with d_max 0.5: reject part_move_too_large (in_check, why gantry), no correction in the answer; a pick_reject row keeps it",
      lambda: stGF == 200 and fG["verdict"] == "reject" and fG["reason"] == "part_move_too_large" and fG["detail"].get("in_check") is True
      and fG["detail"]["why"] == "gantry" and abs(fG["detail"]["d"] - 0.45) < 0.01 and fG["detail"]["lim"] == vsess.PART_VERIFY_MAX_MM
      and all(fG["result"][k] is None for k in cs.PART_CORRECTION_KEYS) and len(rowsG) == 1 and rowsG[0]["kind"] == "pick_reject"
      and rowsG[0]["pick"]["correction"] is not None, lambda: json.dumps(fG)[:300])
rigG2 = rig7(832, v0=(0.35, 0.0))
rigG2.start(rig_publish)
runG2 = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0, "d_max_mm": 0.5}, rigG2, calib=CALIB7)
rigG2.stop()
stG2, fG2 = runG2["end"] or (None, {})
check("S4: 0.35 mm off with d_max 0.5: ok, and part_verify begins with that correction (the bound of the check is the verify's)",
      lambda: stG2 == 200 and fG2["verdict"] == "ok" and math.hypot(*fG2["gantry_add_mm"]) <= vsess.PART_VERIFY_MAX_MM, lambda: json.dumps(fG2)[:200])
PVG = dict({k: fG2["result"][k] for k in PV_KEYS}, verdict="ok")
stVG, bVG = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": PVG}, "status": rigG2.status(), "calib": CALIB7})
if cs._session is not None:
    v2("POST", "/api/v2/session/%s/cancel" % cs._session.id)
check("S4: and that part_verify begins (its gantry move is within 0.4 mm)", lambda: stVG == 200 and bVG.get("ok") is True, lambda: json.dumps(bVG)[:200])
check("S4: the verify limits as one function: 1700 steps passes, -1701 is part_move_too_large (rotation, in_check); 0.4 mm passes",
      lambda: vsess._verify_move_check({"gantry_add_mm": [0.0, 0.0], "r_steps": 1700}) == (True, None, None)
      and vsess._verify_move_check({"gantry_add_mm": [0.0, 0.0], "r_steps": -1701})[1] == "part_move_too_large"
      and vsess._verify_move_check({"gantry_add_mm": [0.0, 0.0], "r_steps": -1701})[2]["why"] == "rotation"
      and vsess._verify_move_check({"gantry_add_mm": [0.4, 0.0], "r_steps": 0}) == (True, None, None), lambda: "")
stPR, bPR = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PV, r_steps=1755)},
                                                "status": rigP.status(), "calib": CALIB7})
check("S4: part_verify refuses a turn of 1755 steps: 409 part_move_too_large, why rotation, nothing begun",
      lambda: stPR == 409 and bPR["reason"] == "part_move_too_large" and bPR["detail"]["why"] == "rotation" and cs._session is None,
      lambda: json.dumps(bPR)[:200])

# S2 and B2 (server): a turn starts from R where the check left it, with the measured scale the check used.
rigR = rig7(841)
rigR.start(rig_publish)
runR = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 22.0, "executor": "server",
                     "run": {"run_uid": "RUN-841", "ref": "R3", "board": "2", "feeder": "5", "attempt": 1}}, rigR, calib=CALIB7)
rigR.stop()
stRF, fR = runR["end"] or (None, {})
PVR = dict({k: fR["result"][k] for k in PV_KEYS}, verdict="ok")
check("S2: the check records R's steps where it left the nozzle (an int, the view-2 belief) and the scale it used",
      lambda: stRF == 200 and isinstance(PVR["r_steps_at_check"], int) and PVR["k_r_assumed"] is False
      and PVR["r_cal_id"] == rcal_id, lambda: json.dumps({k: PVR.get(k) for k in ("r_steps_at_check", "k_r_assumed", "r_cal_id")}))
stRA, bRA = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": PVR}, "status": rigR.status(), "calib": CALIB7})
if cs._session is not None:
    v2("POST", "/api/v2/session/%s/cancel" % cs._session.id)
check("S2: a turn begins while R is where the check left it", lambda: stRA == 200 and bRA.get("ok") is True, lambda: json.dumps(bRA)[:200])
rigR.apply({"op": "r", "nozzle": 1, "steps": 5000})      # R moves after the check: the status says so
stRM, bRM = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": PVR}, "status": rigR.status(), "calib": CALIB7})
check("S2: R moved 5000 steps since the check: a turn is refused pose_mismatch (why r) with both figures, nothing begun",
      lambda: stRM == 409 and bRM["reason"] == "pose_mismatch" and bRM["detail"]["why"] == "r" and cs._session is None
      and bRM["detail"]["r_now"] - bRM["detail"]["r_at_check"] == 5000, lambda: json.dumps(bRM)[:200])
stRZ, bRZ = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PVR, r_steps=0)},
                                                "status": rigR.status(), "calib": CALIB7})
if cs._session is not None:
    v2("POST", "/api/v2/session/%s/cancel" % cs._session.id)
check("S2: the same moved R with 0 steps (the XY repeat) begins: a verify that turns nothing does not depend on R's base",
      lambda: stRZ == 200, lambda: json.dumps(bRZ)[:200])
stKA, bKA = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PVR, k_r_assumed=True)},
                                                "status": rigR.status(), "calib": CALIB7})
stKB, bKB = v2("POST", "/api/v2/session/begin", {"kind": "part_verify", "params": {"part": dict(PVR, r_cal_id="r_cal-0000000000000000")},
                                                "status": rigR.status(), "calib": CALIB7})
check("B2 (server): a turn from a check made with the factory figure, or with another R record, is refused r_cal_missing (why turn)",
      lambda: stKA == 409 and bKA["reason"] == "r_cal_missing" and bKA["detail"]["why"] == "turn"
      and stKB == 409 and bKB["reason"] == "r_cal_missing" and bKB["detail"]["why"] == "turn" and cs._session is None,
      lambda: json.dumps([bKA, bKB])[:300])

# S3: the XY repeat after a turn must carry that turn's angle: the server predicts the centre from it.
rigP.start(rig_publish)
runX = play("part_verify", {"part": dict(PV, r_steps=0)}, rigP, calib=CALIB7)          # the page's ↔, as fixed
rigP.stop()
rigP.start(rig_publish)
runWX = play("part_verify", {"part": dict(PV, r_steps=0, rotate_deg_actual=0.0)}, rigP, calib=CALIB7)   # ↔ as it was
rigP.stop()
stXF, fX = runX["end"] or (None, {})
stWF, fW = runWX["end"] or (None, {})
check("S3: ↔ after a 20 deg-class turn: with the turn's angle the centre residual is under 10 um; with 0 it is over 10 um",
      lambda: stXF == 200 and fX["result"]["centre_residual_um"] < 10.0 and stWF == 200 and fW["result"]["centre_residual_um"] > 10.0,
      lambda: json.dumps({"turn_angle": fX.get("result", {}).get("centre_residual_um"),
                          "zero_angle": fW.get("result", {}).get("centre_residual_um"), "dphi": PV["rotate_deg_actual"]}))

# S7: the evidence images are written while _store_lock is held (a part check, and a calibration), and a prune
# waits for that lock. Without it, a prune between a crop's write and its row can delete the crop.
seen_locks = []
_orig_store_image = cs._store_image


def _spy_store_image(jpeg):
    seen_locks.append(cs._store_lock.locked())
    return _orig_store_image(jpeg)


rigW = rig7(851)
rigW.start(rig_publish)
cs._store_image = _spy_store_image
try:
    runW = play("part", {"nozzle": 1, "pkg": "0201", "target_deg": 10.0}, rigW, calib=CALIB7)
finally:
    cs._store_image = _orig_store_image
rigW.stop()
n_part_locks = len(seen_locks)
check("S7: a part check writes each crop while _store_lock is held (three crops, all locked)",
      lambda: runW["end"] is not None and n_part_locks >= 3 and all(seen_locks), lambda: str(seen_locks))
rigCL = vs.FakeRig(pose_noise_mm=0.001, seed=86)
rigCL.set_top(1536, 1024, A=A_TRUE)
rigCL.start(rig_publish)
seen_locks[:] = []
cs._store_image = _spy_store_image
try:
    # No hook: knock moves the plate mid-run, which ends the run before any finish stores a frame.
    runCL = play("plate", {"pitch_mm": 1.0, "plate_mm": 50}, rigCL)
finally:
    cs._store_image = _orig_store_image
rigCL.stop()
check("S7: a calibration's frames are written while _store_lock is held too",
      lambda: runCL["end"] is not None and len(seen_locks) >= 1 and all(seen_locks), lambda: str(seen_locks)[:120])
held_by = []
prune_t = threading.Thread(target=lambda: held_by.append(cs._prune_images()), daemon=True)
cs._store_lock.acquire()
try:
    prune_t.start()
    prune_t.join(0.3)
    waited = prune_t.is_alive()
finally:
    cs._store_lock.release()
prune_t.join(10)
check("S7: a prune waits for _store_lock: it does not finish while a writer holds it, and finishes once it is free",
      lambda: waited and not prune_t.is_alive() and len(held_by) == 1, lambda: str((waited, held_by[:1])))

check("the contract's shapes held for every answer the service gave in this section", lambda: not CONTRACT_FAILS,
      lambda: "; ".join(CONTRACT_FAILS[:4]))
check("the contract file names the new refusal reasons that REASONS holds", lambda: set(CONTRACT["refusals_new"]) <= set(vsess.REASONS),
      lambda: str(sorted(set(CONTRACT["refusals_new"]) - set(vsess.REASONS))))

# --- the reason ids -----------------------------------------------------------------------
# plan0201 section 7's table, every reason in it (the page's VISION_FA is checked against REASONS).
SECTION7 = ("camera_offline", "camera_stale", "not_settled", "pixel_format", "image_size_changed", "camera_changed",
            "session_busy", "runner_active", "plan_outside_limits", "too_few_dots", "index_ambiguous", "fit_residual",
            "ref_focus_not_set", "tip_not_found", "focus_not_found", "z_not_moved", "nozzle_unhomed",
            "nozzle_not_measured", "no_bottom_map", "r_not_turned", "views_disagree", "terminals_not_found",
            "terminal_spacing", "size_mismatch", "extra_material", "off_axis", "angle_too_large",
            "reference_nozzle_missing", "origin_refused", "stopped")
src_vs = open(os.path.join(ROOT, "vision_session.py"), encoding="utf-8").read()
vs_lit = set(re.findall(r'Refusal\(\d+,\s*"([a-z_]+)"', src_vs)) | set(re.findall(r'_Abort\("([a-z_]+)"', src_vs)) \
    | set(re.findall(r'_end\("([a-z_]+)"', src_vs)) | set(re.findall(r'"reason":\s*"([a-z_]+)"', src_vs))
R = set(vsess.REASONS)
check("vision_session.REASONS: every reason id of plan0201 section 7, each once", set(SECTION7) <= R and len(R) == len(vsess.REASONS),
      str(sorted(set(SECTION7) - R)))
check("REASONS also holds every id camera_service answers (V2_REASONS) and every id vision_session raises",
      set(cs.V2_REASONS) <= R and vs_lit <= R and len(vs_lit) >= 12, "%s / %s" % (sorted(set(cs.V2_REASONS) - R), sorted(vs_lit - R)))
check("every reason the session and cal endpoints answered in this run is in REASONS", SESSION_SEEN <= R and len(SESSION_SEEN) >= 12,
      "%s; seen %s" % (sorted(SESSION_SEEN - R), sorted(SESSION_SEEN)))

# vision_session imports with numpy and cv2 stubbed (test_evidence_archive.py imports camera_service that way).
stub = ("import sys, types; sys.path.insert(0, %r); sys.modules['numpy'] = types.ModuleType('numpy');"
        " sys.modules['cv2'] = types.ModuleType('cv2'); import vision_session as v; print(len(v.REASONS))") % ROOT
proc = subprocess.run([sys.executable, "-I", "-c", stub], capture_output=True, text=True, timeout=60)
check("vision_session imports with numpy and cv2 stubbed: no module-level numpy or OpenCV call",
      proc.returncode == 0 and proc.stdout.strip() == str(len(vsess.REASONS)), (proc.stderr or proc.stdout)[-300:])
check("no socket was opened by the sessions either", not SOCKET_ATTEMPTS, "%d attempts" % len(SOCKET_ATTEMPTS))
print("      (section 8: %.1f s)" % (time.time() - t8))

shutil.rmtree(VCAL, ignore_errors=True)
shutil.rmtree(EVID, ignore_errors=True)

print()
print("%.1f s" % (time.time() - T_START))
print("FAILED: " + ", ".join(fails) if fails else "all checks passed")
sys.exit(1 if fails else 0)
