"""camera_service /api/v2/aoi: the top camera's pictures of a site before and after a part is placed, the
inspection on them, and the board's verdict (aoi_core.py does the judging; this service takes the pictures
and keeps them).

Run:
    python3 -I scripts/test_aoi_service.py

Only the camera SDK is stubbed (an empty MvCameraControl_class); cv2 and numpy are real. A thread plays the
camera's grab loop: it hands synthetic frames (scripts/aoi_synth.py: the same board before and after a part is
placed, with a known truth, three independent draws of the sensor noise) to camera_service's real FrameSlot,
and every endpoint is called through v2_dispatch (and, for the HTTP plumbing, through StreamHandler with
in-memory streams). The AOI folder and the evidence archive are temporary. No socket is opened: socket.socket
is replaced before camera_service is imported, and every attempt to make one is counted and must be zero.

What this proves is the service's logic - what it stores, what it refuses, what it counts - on synthetic
pictures. It does not prove the optics (aoi_core.py's header says what it does not claim).
"""
import http.client
import io
import json
import math
import os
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

import aoi_core as ac
import aoi_synth as sy

print("python %s | cv2 %s | numpy %s" % (sys.version.split()[0], cv2.__version__, np.__version__))

fails = []
T_START = time.time()


def check(name, cond, info=""):
    """cond and info may be callables: a check on a response that lacks the key it reads then FAILS with
    the exception as its info, instead of ending the run before the later checks."""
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


SOCKET_ATTEMPTS = []


def _no_socket(*a, **k):
    SOCKET_ATTEMPTS.append(a)
    raise RuntimeError("this test opens no socket")


socket.socket = _no_socket
socket.create_connection = _no_socket

MONO8 = 0x01080001
sys.modules["MvCameraControl_class"] = types.ModuleType("MvCameraControl_class")

import camera_service as cs   # noqa: E402  (after the stubs, deliberately)

TMP = tempfile.mkdtemp(prefix="aoi-svc-")
cs.AOI_ROOT = os.path.join(TMP, "aoi")
EVID = os.path.join(TMP, "evidence")
cs.EVIDENCE_ROOT = EVID
cs.EVIDENCE_IMAGES = os.path.join(EVID, "images")
cs.EVIDENCE_RECORDS = os.path.join(EVID, "records")
cs.VCAL_ROOT = os.path.join(TMP, "vcal")          # no calibration: the identity check has nothing to compare
cs.FRESH_TIMEOUT_S = 0.4
cs.SETTLE_TIMEOUT_S = 0.6
cs.cam_settings["top"]["exposure"] = 5000.0
cs.cam_settings["top"]["gain"] = 0.0
cs.frame_slots["top"] = cs.FrameSlot()
check("camera_service imported aoi_core and vision_core", cs.aoi is ac and cs.AOI_ERROR is None and cs.vcore is not None,
      str(cs.AOI_ERROR))

SEEN_REASONS = set()
ANSWERS = []    # every (method, path, status, answer) of the run, in order: section 9 picks the ones the page reads


def v2(method, path, obj=None, origin="http://localhost:8080", **q):
    body = b"" if method == "GET" else json.dumps(obj or {}).encode("utf-8")
    hdrs = {} if method == "GET" or origin is None else {"Origin": origin, "Content-Type": "application/json"}
    status, out = cs.v2_dispatch(method, path, {k: [str(v)] for k, v in q.items()}, hdrs, body)
    out = json.loads(cs.vcore.canonical_json(out).decode("utf-8"))
    if out.get("reason"):
        SEEN_REASONS.add(out["reason"])
    ANSWERS.append((method, path, status, out))
    return status, out


def code_of(out):
    return (out.get("detail") or {}).get("code")


# ---------------------------------------------------------------------------------------
# The grab loop's stand-in: it hands frames to the real FrameSlot until it is stopped.
# ---------------------------------------------------------------------------------------
class Feeder(threading.Thread):
    def __init__(self):
        super().__init__(daemon=True)
        self.lk = threading.Lock()
        self.frames = []
        self.serial = "TOP-0001"
        self.num = 0
        self.alive = True

    def set(self, frames, serial=None):
        with self.lk:
            self.frames = list(frames)
            if serial is not None:
                self.serial = serial

    def run(self):
        n = 0
        while self.alive:
            with self.lk:
                frames, serial = self.frames, self.serial
            if frames:
                img = frames[n % len(frames)]
                n += 1
                self.num += 1
                h, w = img.shape
                info = types.SimpleNamespace(nFrameNum=self.num, enPixelType=MONO8, nFrameLen=int(img.size),
                                             nHostTimeStamp=int(time.time() * 1000))
                cs.frame_slots["top"].publish(img, cs._frame_meta(info, w, h, "top", serial))
            time.sleep(0.004)


feeder = Feeder()
feeder.start()

PAD = 20
J = sy.cam_J(29.0)
JL = J.tolist()
NSTREAM = 3
SCENES = {}


def box_shape(pkg):
    half = ac.crop_half_px(ac.CHIPS[pkg]["L"], J)
    return 2 * half, 2 * half


def frame_around(crop):
    """A camera frame with the crop in its middle: the service cuts the same box out of it."""
    h, w = crop.shape
    fr = np.full((h + 2 * PAD, w + 2 * PAD), 120, dtype=np.uint8)
    fr[PAD:PAD + h, PAD:PAD + w] = crop
    return fr


def scene(seed, pkg="0603", **kw):
    """Three noise draws of the same ref and post pictures, as camera frames, and the truth."""
    shape = box_shape(pkg)
    refs, posts = [], []
    part = nbs = truth = None
    for s in range(1, NSTREAM + 1):
        ref, post, part, nbs, truth = sy.pair(seed, pkg, J, shape=shape, noise_stream=s, **kw)
        refs.append(frame_around(ref))
        posts.append(frame_around(post))
    sc = {"ref_frames": refs, "post_frames": posts, "part": part, "nbs": nbs, "truth": truth, "pkg": pkg,
          "seed": seed, "shape": shape}
    SCENES[seed] = sc
    return sc


def capture(job, sc, role, J_=None, part=None):
    feeder.set(sc["ref_frames"] if role == "ref" else sc["post_frames"])
    time.sleep(0.05)
    body = {"job": job, "role": role, "part": part or {"ref": sc["part"]["ref"], "k": 1, "pkg": sc["pkg"]},
            "cam": {"J_px_per_mm": JL if J_ is None else J_}}
    return v2("POST", "/api/v2/aoi/capture", body)


def inspect(job, sc, rot=None, **extra):
    body = {"job": job, "part": {"ref": sc["part"]["ref"], "k": 1, "pkg": sc["pkg"],
                                 "rot_deg": sc["part"]["rot_deg"] if rot is None else rot, "axis0_deg": 0.0}}
    body.update(extra)
    return v2("POST", "/api/v2/aoi/inspect", body)


def both(job, sc):
    a = capture(job, sc, "ref")
    b = capture(job, sc, "post")
    return a, b


def records(**f):
    return cs._read_records(limit=1000, **f)


# ---------------------------------------------------------------------------------------------
# 1. Plumbing and bad requests
# ---------------------------------------------------------------------------------------------
JOB = "job_a"
sc1 = scene(101, "0603")
st, out = v2("POST", "/api/v2/aoi/capture", {"job": JOB}, origin="http://evil.example")
check("a POST from another origin is refused before anything else (403 origin_refused)",
      st == 403 and out["reason"] == "origin_refused")
cs.aoi = None
st, out = v2("POST", "/api/v2/aoi/capture", {"job": JOB})
st2, out2 = v2("GET", "/api/v2/aoi/jobs")
cs.aoi = ac
check("without aoi_core every /api/v2/aoi path answers 503 vision_unavailable and says why",
      st == 503 and out["reason"] == "vision_unavailable" and st2 == 503 and out2["reason"] == "vision_unavailable"
      and "error" in out["detail"])
status, out = cs.v2_dispatch("POST", "/api/v2/aoi/capture", {}, {}, b"[1, 2]")
check("a JSON list as the body is bad_json", status == 400 and out["reason"] == "bad_json")

good = {"job": JOB, "role": "ref", "part": {"ref": "R101", "k": 1, "pkg": "0603"}, "cam": {"J_px_per_mm": JL}}


def variant(**ch):
    b = json.loads(json.dumps(good))
    for k, v in ch.items():
        if v is KeyError:
            b.pop(k, None)
        else:
            b[k] = v
    return b


bad_cases = {
    "job with a slash": variant(job="../x"),
    "job missing": variant(job=KeyError),
    "empty job": variant(job=""),
    "role unknown": variant(role="both"),
    "part missing": variant(part=KeyError),
    "ref with a slash": variant(part={"ref": "R1/2", "k": 1, "pkg": "0603"}),
    "k a float": variant(part={"ref": "R101", "k": 1.5, "pkg": "0603"}),
    "k a boolean": variant(part={"ref": "R101", "k": True, "pkg": "0603"}),
    "k negative": variant(part={"ref": "R101", "k": -1, "pkg": "0603"}),
    "cam missing": variant(cam=KeyError),
    "J with a string": variant(cam={"J_px_per_mm": [["a", 0], [0, 1]]}),
    "J singular": variant(cam={"J_px_per_mm": [[1, 2], [2, 4]]}),
    "J with a pixel of 5 mm": variant(cam={"J_px_per_mm": [[0.2, 0], [0, 0.2]]}),
    "J with a pixel of 1 um": variant(cam={"J_px_per_mm": [[1000, 0], [0, 1000]]}),
    "target_mm a string": variant(target_mm="10,20"),
    "target_mm with one number": variant(target_mm=[10.0]),
    "target_mm with a boolean": variant(target_mm=[True, 2.0]),
    "target_mm 2 m away": variant(target_mm=[2000.0, 0.0]),
    "cam_offset_mm of 9 mm": variant(cam_offset_mm=[9.0, 0.0]),
    "cam_offset_mm with a null": variant(cam_offset_mm=[None, 0.0]),
}
wrong = []
for name, body in bad_cases.items():
    st, out = v2("POST", "/api/v2/aoi/capture", body)
    if not (st == 400 and out["reason"] == "bad_request"):
        wrong.append("%s -> %s %s" % (name, st, out.get("reason")))
check("bad capture requests are 400 bad_request, each", not wrong, "; ".join(wrong))
st, out = v2("POST", "/api/v2/aoi/capture", variant(part={"ref": "R101", "k": 1, "pkg": "9999"}))
check("an unknown package without a size is refused with code package_unsupported",
      st == 400 and code_of(out) == "package_unsupported", json.dumps(out))
st, out = v2("POST", "/api/v2/aoi/capture", variant(cam={"J_px_per_mm": [[1000, 0], [0, 1000]]}))
check("a scale that is no camera's is refused with code aoi_scale and the limits", st == 400 and code_of(out) == "aoi_scale"
      and out["detail"].get("lo") == cs.AOI_PX_MM[0], json.dumps(out))
st, out = v2("POST", "/api/v2/aoi/board", {"job": JOB, "expected": []})
check("a board verdict with nothing expected is refused (it would accept an empty board)",
      st == 400 and code_of(out) == "aoi_nothing_expected")
st, out = v2("POST", "/api/v2/aoi/board", {"job": JOB, "expected": [{"ref": "A", "k": 1}, {"ref": "A", "k": 1}]})
check("a part listed twice as expected is refused", st == 400 and code_of(out) == "aoi_duplicate_expected")
st, out = v2("POST", "/api/v2/aoi/board", {"job": JOB, "expected": [{"ref": "A", "k": 1}]})
check("a board verdict for a job that does not exist is 404", st == 404 and out["reason"] == "not_found")
st, out = v2("GET", "/api/v2/aoi/job", job="nope")
check("GET job of a job that does not exist is 404; of an invalid id is 400",
      st == 404 and v2("GET", "/api/v2/aoi/job", job="a/b")[0] == 400)

# ---------------------------------------------------------------------------------------------
# 2. Capture
# ---------------------------------------------------------------------------------------------
cs.frame_slots["top"] = cs.FrameSlot()          # no frames flowing
feeder.set([])
st, out = v2("POST", "/api/v2/aoi/capture", good)
check("no frames from the camera: 503 camera_stale, nothing stored", st == 503 and out["reason"] == "camera_stale"
      and not os.path.exists(os.path.join(cs.AOI_ROOT, JOB)), json.dumps(out))

st, out = capture(JOB, sc1, "post")
check("a post picture before any reference: 404 not_found, code aoi_no_reference",
      st == 404 and out["reason"] == "not_found" and code_of(out) == "aoi_no_reference", json.dumps(out))

st, rc = capture(JOB, sc1, "ref")
pic = rc.get("picture", {})
png_path = os.path.join(cs.AOI_ROOT, JOB, "refs", "R101__1.png")
check("reference captured: 200 ok, role ref, key R101__1", st == 200 and rc.get("ok") and rc["role"] == "ref"
      and rc["key"] == "R101__1", json.dumps(rc)[:300])
blob = open(png_path, "rb").read()
import hashlib  # noqa: E402
check("the stored PNG hashes to the sha256 in its metadata", hashlib.sha256(blob).hexdigest() == pic.get("sha256")
      and pic.get("bytes") == len(blob))
stored = cv2.imdecode(np.frombuffer(blob, np.uint8), cv2.IMREAD_UNCHANGED)
box = pic["box"]
fw, fh = sc1["ref_frames"][0].shape[1], sc1["ref_frames"][0].shape[0]
check("the crop is centred on the camera's axis: its centre is the frame's centre ((w-1)/2, (h-1)/2)",
      abs(box["x0"] + (box["w"] - 1) / 2.0 - (fw - 1) / 2.0) < 1e-9 and abs(box["y0"] + (box["h"] - 1) / 2.0 - (fh - 1) / 2.0) < 1e-9,
      json.dumps(box))
check("the stored picture has the box's shape and is uint8", stored.shape == (box["h"], box["w"]) and stored.dtype == np.uint8)
crops = [f[box["y0"]:box["y0"] + box["h"], box["x0"]:box["x0"] + box["w"]].astype(np.float32) for f in sc1["ref_frames"]]
want = np.clip(np.rint(np.mean(np.stack(crops), 0)), 0, 255).astype(np.uint8)
check("the stored picture is the mean of the three frames, rounded (any three consecutive frames: the same picture)",
      np.array_equal(stored, want), "max |d| %d" % int(np.abs(stored.astype(int) - want.astype(int)).max()))
check("the metadata names the frames, the camera, the exposure, the scale and the settle",
      len(pic["frame_seqs"]) == 3 and pic["serial"] == "TOP-0001" and pic["exposure"] == 5000.0
      and pic["J_px_per_mm"][0][0] == JL[0][0] and pic["settle"]["frames"] == 3 and pic["settle"]["judged"] >= 1
      and pic["settle"]["spread_px"] <= cs.AOI_SETTLE_PX, json.dumps(pic["settle"]))
check("the job's own record names its camera and picture size", json.load(open(os.path.join(cs.AOI_ROOT, JOB, "job.json")))["serial"]
      == "TOP-0001")
st, rc2 = capture(JOB, sc1, "ref")
check("a reference taken again before anything was placed is allowed (and, of the same frames, the same picture)",
      st == 200 and rc2["picture"]["sha256"] == pic["sha256"])

# a post picture with another scale or camera
st, out = capture(JOB, sc1, "post", J_=sy.cam_J(31.0).tolist())
check("a post picture with another scale than the reference's: 400 code aoi_geometry_changed, nothing stored",
      st == 400 and code_of(out) == "aoi_geometry_changed"
      and not os.path.exists(os.path.join(cs.AOI_ROOT, JOB, "posts", "R101__1.png")), json.dumps(out)[:300])
feeder.set(sc1["post_frames"], serial="TOP-0002")
time.sleep(0.05)
st, out = v2("POST", "/api/v2/aoi/capture", dict(good, role="post"))
check("a post picture from another camera than the reference's: 409 camera_changed, code aoi_reference_camera",
      st == 409 and out["reason"] == "camera_changed" and code_of(out) == "aoi_reference_camera", json.dumps(out)[:300])
feeder.set([cv2.resize(f, (f.shape[1] + 8, f.shape[0] + 8)) for f in sc1["post_frames"]], serial="TOP-0001")
time.sleep(0.05)
st, out = v2("POST", "/api/v2/aoi/capture", dict(good, role="post"))
check("a post picture of another size than the reference's: 409 image_size_changed",
      st == 409 and out["reason"] == "image_size_changed" and code_of(out) == "aoi_reference_camera", json.dumps(out)[:300])
feeder.set(sc1["post_frames"], serial="TOP-0001")

# moving
mov = [np.roll(sc1["post_frames"][0], 4 * i, axis=1) for i in range(12)]
st, out = capture(JOB, dict(sc1, post_frames=mov), "post")
check("frames that do not agree (a picture moving 4 px per frame): 200 ok false, not_settled with spread and tol, nothing stored",
      st == 200 and out["ok"] is False and out["reason"] == "not_settled" and out["detail"]["spread"] > cs.AOI_SETTLE_PX
      and out["detail"]["tol"] == cs.AOI_SETTLE_PX and not os.path.exists(os.path.join(cs.AOI_ROOT, JOB, "posts", "R101__1.png")),
      json.dumps(out)[:300])
st, ps = capture(JOB, sc1, "post")
check("the post picture: 200 ok", st == 200 and ps.get("ok") and ps["role"] == "post", json.dumps(ps)[:200])
check("the post picture is cut like the reference", ps["picture"]["box"] == pic["box"])
st, out = capture(JOB, sc1, "ref")
check("a reference cannot be taken again once a post picture exists (it would contain the part): 400 aoi_reference_locked",
      st == 400 and code_of(out) == "aoi_reference_locked", json.dumps(out)[:300])

# no texture
rng = np.random.default_rng(5)
flat_frames = [np.clip(np.rint(120 + rng.normal(0, 1.2, (box["h"] + 2 * PAD, box["w"] + 2 * PAD))), 0, 255).astype(np.uint8)
               for _ in range(NSTREAM)]
flat_sc = {"ref_frames": flat_frames, "post_frames": flat_frames, "part": {"ref": "FLAT1"}, "pkg": "0603"}
st, fr = capture(JOB, flat_sc, "ref")
check("frames with no texture are accepted and say that their settle was NOT judged (judged 0)",
      st == 200 and fr["picture"]["settle"]["judged"] == 0, json.dumps(fr.get("picture", {}).get("settle")))

# crop larger than the frame
tiny = [np.full((120, 120), 100, dtype=np.uint8) + (np.arange(120 * 120).reshape(120, 120) % 7).astype(np.uint8) for _ in range(3)]
st, out = capture(JOB, dict(flat_sc, ref_frames=tiny), "ref", part={"ref": "BIG1", "k": 1, "pkg": "0603"})
check("a crop larger than the camera's picture is refused (400 aoi_crop_exceeds_frame)",
      st == 400 and code_of(out) == "aoi_crop_exceeds_frame", json.dumps(out)[:300])

# ---------------------------------------------------------------------------------------------
# 3. Inspect
# ---------------------------------------------------------------------------------------------
st, out = inspect(JOB, sc1)
res = out.get("result", {})
t1 = sc1["truth"]
check("a part placed within a few microns and a degree of its program: ok true, verdict pass",
      st == 200 and out["ok"] and out["verdict"] == "pass", json.dumps(out)[:400])
check("... and its measured place is the truth to within 10 um and 0.5 degrees",
      math.hypot(res["offset_mm"]["x"] - t1[0], res["offset_mm"]["y"] - t1[1]) * 1000 < 10
      and abs(ac.wrap(res["angle"]["measured_deg"] - t1[2], 180.0)) < 0.5,
      "%s %s" % (res.get("offset_mm"), res.get("angle")))
check("the answer carries the code that judged, the pictures it used, and how long it took",
      res["schema"] == "smt-aoi/1" and res["capture"]["ref"]["sha256"] == pic["sha256"]
      and res["capture"]["post"]["sha256"] == ps["picture"]["sha256"] and res["elapsed_ms"] > 0, json.dumps(res["capture"])[:200])
ev = out["evidence"]
check("both pictures are in the evidence archive, named by their hashes",
      all(os.path.exists(cs._image_path(d)) for d in (ev["ref"], ev["post"])) and ev["ref"] != ev["post"], json.dumps(ev))
rows = records(kind="post_place")
row = rows[0] if rows else {}
check("one evidence row: kind post_place, cam top, outcome ok for a pass, both crops, the part's ref",
      len(rows) == 1 and row["cam"] == "top" and row["outcome"] == "ok" and row["crops"] == [ev["ref"], ev["post"]]
      and row["image"] == ev["post"] and row["refdes"] == "R101" and row["evidence_id"] == ev["id"], json.dumps(row)[:300])
check("the row's evidence id is the content address of the body it carries",
      cs.vcore.record_id("aoi_part", row["aoi"]) == ev["id"])
jl = open(os.path.join(cs.AOI_ROOT, JOB, "results.jsonl")).read().strip().splitlines()
jr = json.loads(jl[-1])
check("results.jsonl got a row naming the exact pictures it judged and the evidence",
      len(jl) == 1 and jr["ref_sha256"] == pic["sha256"] and jr["post_sha256"] == ps["picture"]["sha256"]
      and jr["evidence"]["id"] == ev["id"] and jr["software"]["sha256"]["aoi_core.py"], jl[-1][:200])

# a part that is not there
sc2 = scene(102, "0603", absent=True)
both(JOB, sc2)
st, out2 = inspect(JOB, sc2)
check("a site where nothing was placed: verdict fail, code missing - never pass",
      st == 200 and out2["verdict"] == "fail" and out2["code"] == "missing", json.dumps(out2)[:300])
# a part turned 90 degrees
sc3 = scene(103, "0603", true=(0.0, 0.0, 90.0))
both(JOB, sc3)
st, out3 = inspect(JOB, sc3, rot=0.0)
check("a part turned 90 degrees: verdict fail", out3["verdict"] == "fail" and out3["code"] in ("rotated", "wrong_part", "size_mismatch"),
      "%s %s" % (out3.get("verdict"), out3.get("code")))
# a part 0.45 mm off
sc4 = scene(104, "0603", true=(0.45, 0.0, 0.0))
both(JOB, sc4)
st, out4 = inspect(JOB, sc4)
check("a part 0.45 mm off: verdict fail (the code is the first check that failed: offset, or the footprint it dragged with it)",
      out4["verdict"] == "fail" and out4["code"] in ("offset", "size_mismatch", "shape_residual"),
      "%s %s %s" % (out4.get("verdict"), out4.get("code"), json.dumps(out4["result"]["offset_mm"])))
# a tolerance given by the caller
sc5 = scene(105, "0603", true=(0.05, 0.0, 0.0))
both(JOB, sc5)
st, out5 = inspect(JOB, sc5, tol={"pos_mm": 0.02})
check("the caller's tolerance is the one applied (0.05 mm off against 0.02 mm: fail) and is echoed",
      out5["verdict"] == "fail" and out5["result"]["tol"]["pos_mm"] == 0.02, json.dumps(out5.get("result", {}).get("tol")))
st, out5b = inspect(JOB, sc5)
check("... and against the default (0.25 W) the same part passes", out5b["verdict"] == "pass", "%s %s" % (out5b.get("verdict"), out5b.get("code")))
st, out5c = inspect(JOB, sc5, tol={"pos_mm": 99})
check("a tolerance out of range is refused", st == 400 and out5c["reason"] == "bad_request")
# no texture: unknown, never pass
st, flat_post = capture("job_flat", flat_sc, "ref", part={"ref": "FLAT1", "k": 1, "pkg": "0603"})
st, flat_post = capture("job_flat", flat_sc, "post", part={"ref": "FLAT1", "k": 1, "pkg": "0603"})
st, outf = v2("POST", "/api/v2/aoi/inspect", {"job": "job_flat", "part": {"ref": "FLAT1", "k": 1, "pkg": "0603", "rot_deg": 0.0}})
check("two pictures of a board with no texture: verdict unknown (never pass)",
      st == 200 and outf["verdict"] == "unknown", "%s %s" % (outf.get("verdict"), outf.get("code")))
# the evidence rows by outcome
byo = {}
for r in records(kind="post_place"):
    byo.setdefault(r["outcome"], []).append(r["refdes"])
check("evidence outcomes: R101 ok; R102, R103, R104, R105 aoi_fail; FLAT1 aoi_unknown",
      "R101" in byo.get("ok", []) and {"R102", "R103", "R104"} <= set(byo.get("aoi_fail", [])) and "FLAT1" in byo.get("aoi_unknown", []),
      json.dumps(byo))

# missing pictures
st, out = v2("POST", "/api/v2/aoi/inspect", {"job": JOB, "part": {"ref": "NOPE", "k": 1, "pkg": "0603"}})
check("inspect of a part never photographed: 404 aoi_no_reference", st == 404 and code_of(out) == "aoi_no_reference")
sc6 = scene(106, "0603")
capture(JOB, sc6, "ref")
st, out = inspect(JOB, sc6)
check("inspect with a reference but no post picture: 404 aoi_no_post", st == 404 and code_of(out) == "aoi_no_post", json.dumps(out)[:200])
st, out = inspect(JOB, sc6, cam={"J_px_per_mm": sy.cam_J(31.0).tolist()})
check("inspect with a scale other than the pictures': refused", st in (400, 404))
capture(JOB, sc6, "post")
st, out = inspect(JOB, sc6, cam={"J_px_per_mm": sy.cam_J(31.0).tolist()})
check("inspect naming a scale other than the one the pictures were taken at: 400 aoi_geometry_changed",
      st == 400 and code_of(out) == "aoi_geometry_changed", json.dumps(out)[:200])
st, out = inspect(JOB, sc6, neighbours="all")
check("neighbours that are not a list are refused", st == 400)
st, out = inspect(JOB, sc6, neighbours=[{"x": 1, "y": 2, "L": 1.6, "W": "wide"}])
check("a neighbour with a non-number is refused", st == 400)
st, out = inspect(JOB, sc6, cam_offset_mm=[9, 0])
check("a camera offset of 9 mm is refused (5 mm limit)", st == 400)
st, out = inspect(JOB, sc6, cam_offset_mm=[0.02, -0.01])
check("a camera offset is accepted and reaches the result's error (offset_mm.cam)",
      st == 200 and out["result"]["offset_mm"].get("cam") is not None, json.dumps(out["result"]["offset_mm"])[:200])

# the camera offset and the target travel with the pictures
JOBO = "job_off"
sco = scene(150, "0603")


def capture_with(job, sc, role, **extra):
    feeder.set(sc["ref_frames"] if role == "ref" else sc["post_frames"])
    time.sleep(0.05)
    body = {"job": job, "role": role, "part": {"ref": sc["part"]["ref"], "k": 1, "pkg": sc["pkg"]}, "cam": {"J_px_per_mm": JL}}
    body.update(extra)
    return v2("POST", "/api/v2/aoi/capture", body)


st, a = capture_with(JOBO, sco, "ref", target_mm=[10.5, 20.25], cam_offset_mm=[0.01, -0.02])
st2, b = capture_with(JOBO, sco, "post", target_mm=[10.5, 20.25], cam_offset_mm=[0.03, 0.04])
check("a capture stores the target and the camera offset it was given (in the answer's picture block)",
      st == 200 and st2 == 200 and a["picture"]["target_mm"] == [10.5, 20.25] and a["picture"]["cam_offset_mm"] == [0.01, -0.02]
      and b["picture"]["cam_offset_mm"] == [0.03, 0.04], json.dumps(b)[:240])
meta_disk = json.load(open(os.path.join(cs.AOI_ROOT, JOBO, "posts", sco["part"]["ref"] + "__1.json")))
check("... and in the picture's file on disk", meta_disk["cam_offset_mm"] == [0.03, 0.04] and meta_disk["target_mm"] == [10.5, 20.25])
st, out = inspect(JOBO, sco)
check("an inspection that gives no camera offset uses the post picture's: cam_offset_source picture, and the result carries it",
      st == 200 and out["result"]["cam_offset_source"] == "picture" and out["result"]["offset_mm"]["cam"] == [0.03, 0.04],
      json.dumps(out["result"]["offset_mm"])[:240])
st, out = inspect(JOBO, sco, cam_offset_mm=[-0.02, 0.01])
check("an inspection that gives one uses it instead: cam_offset_source request",
      st == 200 and out["result"]["cam_offset_source"] == "request" and out["result"]["offset_mm"]["cam"] == [-0.02, 0.01])
JOBN = "job_nooff"
scn = scene(151, "0603")
both(JOBN, scn)
st, out = inspect(JOBN, scn)
check("pictures stored without an offset: the inspection says cam_offset_source none and uses 0, 0",
      st == 200 and out["result"]["cam_offset_source"] == "none" and out["result"]["offset_mm"]["cam"] == [0.0, 0.0],
      json.dumps(out["result"]["offset_mm"])[:240])
pj = os.path.join(cs.AOI_ROOT, JOBN, "posts", scn["part"]["ref"] + "__1.json")
mj = json.load(open(pj))
mj["cam_offset_mm"] = [99.0, "x"]
open(pj, "w").write(json.dumps(mj))
st, out = inspect(JOBN, scn)
check("a stored offset that is not usable (99, 'x') is not used: cam_offset_source none",
      st == 200 and out["result"]["cam_offset_source"] == "none", json.dumps(out)[:200])

nb_in = [{"x": 0.05 * (i % 20), "y": 0.05 * (i // 20), "ang": 0, "L": 1.0, "W": 0.5} for i in range(500)]
kept = cs._aoi_neighbours(nb_in + [{"x": 500, "y": 500, "L": 1, "W": 1}], ac.crop_half_mm(1.6))
check("neighbours: only those that can reach the crop, at most AOI_MAX_NEIGHBOURS, nearest first",
      len(kept) == cs.AOI_MAX_NEIGHBOURS and all(math.hypot(a["x"], a["y"]) <= math.hypot(b["x"], b["y"]) + 1e-12
                                                  for a, b in zip(kept, kept[1:])) and all(k_["x"] < 100 for k_ in kept))

# an evidence archive that cannot be written
orig_ev = cs._aoi_evidence
cs._aoi_evidence = lambda *a, **k: (_ for _ in ()).throw(OSError("disk full"))
st, outE = inspect(JOB, sc1)
cs._aoi_evidence = orig_ev
last = json.loads(open(os.path.join(cs.AOI_ROOT, JOB, "results.jsonl")).read().strip().splitlines()[-1])
check("evidence that cannot be written does not lose the result: ok true, evidence null, evidence_error says why, the row records it",
      st == 200 and outE["ok"] and outE["evidence"] is None and "disk full" in outE["evidence_error"]
      and last["evidence"] is None and "disk full" in last["evidence_error"], json.dumps(outE)[:200])

# a corrupted stored picture
path = os.path.join(cs.AOI_ROOT, JOB, "posts", "R106__1.png")
b0 = open(path, "rb").read()
open(path, "wb").write(b0[:-5] + b"xxxxx")
st, out = inspect(JOB, sc6)
open(path, "wb").write(b0)
check("a stored picture that no longer hashes to its record: 500 internal_error, code aoi_store_corrupt",
      st == 500 and out["reason"] == "internal_error" and code_of(out) == "aoi_store_corrupt", json.dumps(out)[:200])

# ---------------------------------------------------------------------------------------------
# 4. The board
# ---------------------------------------------------------------------------------------------
JOB2 = "job_b"
good_sc = [scene(200 + i, "0603", true=(0.01 * i, -0.01 * i, 0.5 * i)) for i in range(3)]
for sc in good_sc:
    both(JOB2, sc)
    inspect(JOB2, sc)
exp = [{"ref": sc["part"]["ref"], "k": 1} for sc in good_sc]
st, bd = v2("POST", "/api/v2/aoi/board", {"job": JOB2, "expected": exp})
check("every expected part passed: the board is accepted", st == 200 and bd["board"]["verdict"] == "accept"
      and bd["board"]["counts"]["pass"] == 3, json.dumps(bd)[:300])
check("board.json was written", os.path.exists(os.path.join(cs.AOI_ROOT, JOB2, "board.json")))
st, bd = v2("POST", "/api/v2/aoi/board", {"job": JOB2, "expected": exp + [{"ref": "NEVER", "k": 1}]})
check("one expected part never inspected: review, and it is named in not_inspected",
      bd["board"]["verdict"] == "review" and bd["board"]["not_inspected"][0]["ref"] == "NEVER", json.dumps(bd["board"])[:300])
bad_sc = scene(210, "0603", absent=True)
both(JOB2, bad_sc)
inspect(JOB2, bad_sc)
exp2 = exp + [{"ref": bad_sc["part"]["ref"], "k": 1}]
st, bd = v2("POST", "/api/v2/aoi/board", {"job": JOB2, "expected": exp2})
check("one part failed: the board is rejected, and the failed part is named",
      bd["board"]["verdict"] == "reject" and bd["board"]["failed"][0]["ref"] == bad_sc["part"]["ref"], json.dumps(bd["board"])[:300])
# the failed part is photographed again after somebody fixed it: the old result is stale
fix_sc = dict(bad_sc, post_frames=scene(210, "0603")["post_frames"])
capture(JOB2, fix_sc, "post")
st, bd = v2("POST", "/api/v2/aoi/board", {"job": JOB2, "expected": exp2})
check("a post picture taken again after the last inspection makes that result stale: the board is review, not accept",
      bd["board"]["verdict"] == "review" and {"ref": bad_sc["part"]["ref"], "k": 1} in bd["board"]["stale"]
      and {"ref": bad_sc["part"]["ref"], "k": 1} in bd["board"]["not_inspected"], json.dumps(bd["board"])[:400])
inspect(JOB2, bad_sc)
st, bd = v2("POST", "/api/v2/aoi/board", {"job": JOB2, "expected": exp2})
check("inspected again on the new picture: the board is accepted", bd["board"]["verdict"] == "accept" and not bd["board"]["stale"],
      json.dumps(bd["board"])[:300])
st, jb = v2("GET", "/api/v2/aoi/job", job=JOB2)
check("GET job: the pictures, the current result of each part (compact) and the board's verdict",
      st == 200 and len(jb["pictures"]) == 4 and all("ref" in p and "post" in p for p in jb["pictures"].values())
      and len(jb["results"]) == 4 and jb["board"]["verdict"]["verdict"] == "accept"
      and all(r["verdict"] == "pass" and r["evidence"]["id"] for r in jb["results"]), json.dumps(jb)[:300])
st, jbs = v2("GET", "/api/v2/aoi/jobs")
names = [j["job"] for j in jbs["jobs"]]
check("GET jobs lists the jobs kept, newest first", st == 200 and set(names) >= {"job_a", "job_b", "job_flat"} and names[0] == "job_b",
      json.dumps(jbs)[:300])

# ---------------------------------------------------------------------------------------------
# 5. Retention of the evidence images: a pass may be evicted under the budget, a fail or an unknown never
# ---------------------------------------------------------------------------------------------
budget0 = cs.EVIDENCE_IMAGE_BUDGET_BYTES
cs.EVIDENCE_IMAGE_BUDGET_BYTES = 0
pr = cs._prune_images()
cs.EVIDENCE_IMAGE_BUDGET_BYTES = budget0
rows_all = records(kind="post_place")
kept_fail = all(os.path.exists(cs._image_path(d)) for r in rows_all if r["outcome"] != "ok" for d in r["crops"])
gone_pass = [r for r in rows_all if r["outcome"] == "ok" and not all(os.path.exists(cs._image_path(d)) for d in r["crops"])]
check("under a zero budget the images of fails and unknowns stay, the images of passes go", kept_fail and len(gone_pass) >= 1,
      json.dumps(pr))

# ---------------------------------------------------------------------------------------------
# 6. HTTP plumbing
# ---------------------------------------------------------------------------------------------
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
    lines = head.decode("latin-1").split("\r\n")
    hdrs = {}
    for line in lines[1:]:
        k, _, v = line.partition(": ")
        hdrs[k.lower()] = v
    return int(lines[0].split()[1]), hdrs, payload


check("GET jobs also gives the packages aoi_core knows, with the body and the default tolerance of each, and the code that judges",
      jbs["packages"]["0603"]["L"] == 1.6 and jbs["packages"]["0603"]["tol"]["pos_mm"] == 0.2 and set(jbs["packages"]) == set(ac.CHIPS)
      and jbs["software"]["sha256"]["aoi_core.py"], json.dumps(jbs["packages"]["0603"]))
st, hd, body = request("GET", "/api/v2/aoi/jobs")
check("GET /api/v2/aoi/jobs through the handler: 200 JSON, no-store", st == 200 and hd.get("cache-control") == "no-store"
      and json.loads(body)["ok"], str(hd))
st, hd, body = request("POST", "/api/v2/aoi/board", {"Origin": "http://localhost:8080", "Content-Type": "application/json"},
                       json.dumps({"job": JOB2, "expected": exp2}).encode())
check("POST /api/v2/aoi/board through the handler: 200 and the verdict", st == 200 and json.loads(body)["board"]["verdict"] == "accept",
      body.decode()[:200])

# ---------------------------------------------------------------------------------------------
# 7. Job retention
# ---------------------------------------------------------------------------------------------
keep0 = cs.AOI_KEEP_JOBS
cs.AOI_KEEP_JOBS = 2
sc7 = scene(300, "0603")
for j in ("job_k1", "job_k2", "job_k3"):
    capture(j, sc7, "ref")
    time.sleep(0.02)
left = sorted(n for n in os.listdir(cs.AOI_ROOT))
cs.AOI_KEEP_JOBS = keep0
check("starting a new job deletes the older ones beyond AOI_KEEP_JOBS (the new one and the newest before it stay)",
      left == ["job_k2", "job_k3"], str(left))

# ---------------------------------------------------------------------------------------------
# 8. Every reason answered is one the page knows
# ---------------------------------------------------------------------------------------------
check("every reason id this section answered is in V2_REASONS", SEEN_REASONS <= set(cs.V2_REASONS),
      str(sorted(SEEN_REASONS - set(cs.V2_REASONS))))
# ---------------------------------------------------------------------------------------------
# 9. The answers the page reads (webui/index.html, the AOI block). scripts/test_aoi_page.mjs replays REAL answers of this
#    service from scripts/fixtures/aoi_page_answers.json, so its stand-in camera service cannot drift from the real one: this
#    section compares the shape (every key path and the kind of value at it) of a fresh answer of each kind with the stored
#    one. A change of an answer's shape fails here until the fixture is rewritten (python3 -I scripts/test_aoi_service.py
#    --write-answers) and the page's reading of it has been reviewed.
# ---------------------------------------------------------------------------------------------
ANSWER_FIXTURE = os.path.join(HERE, "fixtures", "aoi_page_answers.json")
VARIABLE_KEYS = ("pictures", "packages")     # dicts keyed by data (a part's key, a package's name): one '*' child


def kind_of(v):
    if v is None:
        return "null"
    if isinstance(v, bool):
        return "bool"
    if isinstance(v, (int, float)):
        return "number"
    if isinstance(v, str):
        return "string"
    return "list" if isinstance(v, list) else "object"


def shape(v, path="", out=None):
    """{key path: sorted kinds seen there}: lists contribute '[]' and the union of their elements, a dict named in
    VARIABLE_KEYS contributes '*' and the union of its values."""
    out = {} if out is None else out
    out.setdefault(path or ".", set()).add(kind_of(v))
    if isinstance(v, dict):
        if path.rsplit(".", 1)[-1] in VARIABLE_KEYS:
            for x in v.values():
                shape(x, path + ".*", out)
        else:
            for k2, x in v.items():
                shape(x, path + "." + k2, out)
    elif isinstance(v, list):
        for x in v:
            shape(x, path + "[]", out)
    return {k2: sorted(x) for k2, x in out.items()}


def pick(path_end, pred):
    for method, path, st_, out_ in ANSWERS:
        if path.endswith(path_end) and pred(st_, out_):
            return out_
    return None


def inspect_with(verdict):
    return pick("/aoi/inspect", lambda st_, o: st_ == 200 and o.get("ok") and o.get("verdict") == verdict)


def board_with(verdict):
    return pick("/aoi/board", lambda st_, o: st_ == 200 and o.get("ok") and o["board"]["verdict"] == verdict)


fresh = {
    "capture_ok": pick("/aoi/capture", lambda st_, o: st_ == 200 and o.get("ok")),
    "inspect_pass": inspect_with("pass"),
    "inspect_fail": inspect_with("fail"),
    "inspect_unknown": inspect_with("unknown"),
    "board_accept": board_with("accept"),
    "board_reject": board_with("reject"),
    "board_review": board_with("review"),
    "job_with_board": pick("/aoi/job", lambda st_, o: st_ == 200 and o.get("ok") and o.get("board") and o.get("results")),
    "jobs": pick("/aoi/jobs", lambda st_, o: st_ == 200 and o.get("ok") and o.get("packages")),
    "refusal_not_settled": pick("/aoi/capture", lambda st_, o: o.get("reason") == "not_settled"),
    "refusal_no_reference": pick("/aoi/job", lambda st_, o: o.get("reason") == "not_found" and (o.get("detail") or {}).get("code") == "aoi_no_reference"),
    "refusal_bad_request": pick("/aoi/capture", lambda st_, o: o.get("reason") == "bad_request" and (o.get("detail") or {}).get("code") == "package_unsupported"),
}
check("the run produced a real answer of every kind the page reads", all(v is not None for v in fresh.values()),
      ", ".join(k2 for k2, v in fresh.items() if v is None))
if "--write-answers" in sys.argv:
    os.makedirs(os.path.dirname(ANSWER_FIXTURE), exist_ok=True)
    with open(ANSWER_FIXTURE, "w", encoding="utf-8") as f:
        json.dump(fresh, f, sort_keys=True, indent=1, ensure_ascii=False)
        f.write("\n")
    print("wrote " + ANSWER_FIXTURE)
stored = {}
if os.path.exists(ANSWER_FIXTURE):
    with open(ANSWER_FIXTURE, encoding="utf-8") as f:
        stored = json.load(f)
check("scripts/fixtures/aoi_page_answers.json holds an answer of every kind", set(stored) == set(fresh), "run with --write-answers")
for kind in sorted(fresh):
    a, b = (shape(fresh[kind]) if fresh[kind] is not None else None), (shape(stored[kind]) if kind in stored else None)
    diff = ""
    if a is not None and b is not None and a != b:
        only_a, only_b = sorted(set(a) - set(b)), sorted(set(b) - set(a))
        changed = sorted(k2 for k2 in set(a) & set(b) if a[k2] != b[k2])
        diff = "new paths %s, gone paths %s, other kinds at %s" % (only_a[:6], only_b[:6], changed[:6])
    check("the answer of kind %s has the shape the page test replays" % kind, a is not None and b is not None and a == b, diff)

check("no socket was opened", not SOCKET_ATTEMPTS)

feeder.alive = False
shutil.rmtree(TMP, ignore_errors=True)
print("\n%d checks failed in %.1f s" % (len(fails), time.time() - T_START))
for f in fails:
    print("  FAILED:", f)
sys.exit(1 if fails else 0)
