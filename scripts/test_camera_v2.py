"""camera_service /api/v2 (plan0201, commit C3): raw fresh frames, identity, health, dots, tip.

Run both ways - the machine PC has OpenCV 4.x, this repo's own python may have 5.x:
    python3 -I scripts/test_camera_v2.py
    <a python with OpenCV 4.x> -I scripts/test_camera_v2.py

Only the camera SDK is stubbed (MvCameraControl_class); cv2 and numpy are real. The stub is a
fake MVS: ctypes structures shaped like the SDK's, and devices that serve synthetic frames
(scripts/vision_synth.py) with a known truth. camera_service's own CameraWorker runs its real
capture_loop over it, so the publish hook, the serial read and the handle release are the
shipped code, not a copy. The endpoints are called through v2_dispatch and, for the HTTP
plumbing, through StreamHandler with in-memory streams.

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
check("POST from http://localhost:8080 passes the Origin check (no route yet in this commit: 404)",
      st == 404 and json.loads(body)["reason"] == "not_found", body.decode())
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
shutil.rmtree(VCAL, ignore_errors=True)

print()
print("%.1f s" % (time.time() - T_START))
print("FAILED: " + ", ".join(fails) if fails else "all checks passed")
sys.exit(1 if fails else 0)
