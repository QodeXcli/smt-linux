"""Exercise the camera service's placement-image archive with cv2 / MVS stubbed out."""
import sys, types, os, tempfile, json, time

# Stub the machine-only imports so the pure archive functions can be loaded here.
cv2 = types.ModuleType("cv2"); cv2.IMWRITE_JPEG_QUALITY = 1
cv2.imencode = lambda ext, img, params=None: (True, types.SimpleNamespace(tobytes=lambda: bytes(img)))
sys.modules["cv2"] = cv2
np = types.ModuleType("numpy"); np.uint8 = int; np.frombuffer = lambda *a, **k: None
sys.modules["numpy"] = np
sys.modules["MvCameraControl_class"] = types.ModuleType("MvCameraControl_class")

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
import camera_service as cs

root = tempfile.mkdtemp()
cs.EVIDENCE_ROOT = root
cs.EVIDENCE_IMAGES = os.path.join(root, "images")
cs.EVIDENCE_RECORDS = os.path.join(root, "records")
cs._evidence_dirs()

fails = []
def check(name, cond):
    print(("PASS  " if cond else "FAIL  ") + name)
    if not cond: fails.append(name)

# 0. vision_core makes no module-level numpy/cv2 call: it imports under these same stubs.
#    camera_service guards that import, so without this check a broken one would pass unseen.
check("vision_core imports with cv2 and numpy stubbed" + ("" if cs.vcore is not None else ": " + str(cs.VCORE_ERROR)),
      cs.vcore is not None)

# 1. The same bytes land under one file, twice over.
d1 = cs._store_image(b"the same frame")
d2 = cs._store_image(b"the same frame")
d3 = cs._store_image(b"a different frame")
check("identical frames store once", d1 == d2 and d1 != d3)
check("the name IS the hash", os.path.basename(cs._image_path(d1)) == d1 + ".jpg")
check("stored bytes come back unchanged", open(cs._image_path(d1), "rb").read() == b"the same frame")

# 2. A digest that is not a digest cannot reach the filesystem.
check("path traversal is refused", cs._image_path("../../etc/passwd") is None)
check("short hex is refused", cs._image_path("abcd") is None)
check("non-hex is refused", cs._image_path("z" * 64) is None)

# 3. Records: newest first, filtered.
now = time.time()
for i, (ref, outcome) in enumerate([("R1","ok"),("R2","reject"),("R3","ok"),("R4","reject")]):
    cs._append_record({"t": now + i, "iso": "x", "cam": "bottom", "kind": "pick_verify",
                       "image": cs._store_image(("img" + ref).encode()), "refdes": ref,
                       "outcome": outcome, "nozzle": str(i + 1)})
recs = cs._read_records(limit=10)
check("newest first", [r["refdes"] for r in recs] == ["R4","R3","R2","R1"])
check("filter by outcome", [r["refdes"] for r in cs._read_records(limit=10, outcome="reject")] == ["R4","R2"])
check("filter by refdes", len(cs._read_records(limit=10, refdes="R3")) == 1)
check("empty filter is not a filter", len(cs._read_records(limit=10, refdes=None, outcome="")) == 4)
check("limit is honoured", len(cs._read_records(limit=2)) == 2)

# 4. Retention: a rejected part's image is never evicted, however old.
cs.EVIDENCE_IMAGE_BUDGET_BYTES = 0   # force eviction of everything evictable
res = cs._prune_images()
survivors = set()
for sub in os.listdir(cs.EVIDENCE_IMAGES):
    for f in os.listdir(os.path.join(cs.EVIDENCE_IMAGES, sub)):
        survivors.add(f[:-4])
rejected = {r["image"] for r in cs._read_records(limit=99) if r["outcome"] == "reject"}
good     = {r["image"] for r in cs._read_records(limit=99) if r["outcome"] == "ok"}
check("every rejected part's image survived", rejected <= survivors)
check("good images were evicted", not (good & survivors))
check("records are never deleted", len(cs._read_records(limit=99)) == 4)
check("prune reports what it did", res["removed"] >= 2 and res["protected"] == 2)

# 5. A record whose image was evicted still names it - pruned != never existed.
evicted = next(r for r in cs._read_records(limit=99) if r["outcome"] == "ok")
check("the record keeps the hash after eviction", len(evicted["image"]) == 64)
check("and the file really is gone", not os.path.exists(cs._image_path(evicted["image"])))

print()
print("FAILED: " + ", ".join(fails) if fails else "all checks passed")
sys.exit(1 if fails else 0)
