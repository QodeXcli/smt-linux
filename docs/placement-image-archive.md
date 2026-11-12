# Placement image archive (2026-10-17)

The owner's observation: *on a Juki, an image is recorded for every part that is picked and
placed, and our UI does not have that.* Correct — and the gap was exactly where it matters.

## What existed, and why it was not enough

`smt_contract::evidence::PlacementProvenanceRecord` (Axiom A7) already recorded, per
placement, the motion setpoints, what vision measured, the correction and its disposition,
the faults latched at the moment of placement, and the outcome. `VisionRecord` carried a
`frame_id` — *the identifier of a frame nobody kept*. The only image that ever existed was
the live MJPEG frame in `camera_service.py`, overwritten about thirty times a second.

So the record could say "confidence 0.96, correction rejected: ConfidenceTooLow" and no
one could ever look at the picture that produced it. That is the difference between a
machine an operator can argue with and one they have to trust.

## The design: content addressing

The store is keyed by the **SHA-256 of the JPEG bytes**:

```text
evidence/images/<first 2 hex>/<full 64 hex>.jpg
evidence/records/<YYYY-MM-DD>.jsonl        one JSON object per line, append only
```

Three properties follow, and they are the reason for the choice rather than a folder of
`R47_20261017_143512.jpg`:

1. **The record names the image by its hash**, so an image cannot be quietly swapped for
   another one without the record ceasing to match. That is what makes it evidence.
2. **Identical frames cost one file.** A nozzle photographed twice stores once.
3. **Writing is idempotent**, so a retried capture cannot produce a second copy. The write
   goes to a `.part` name and is renamed, so a crash mid-write cannot leave a truncated
   file under a hash that promises its contents.

### Where each half lives, and why

| half | where | why there |
|---|---|---|
| the bytes, the index, retention | `camera_service.py` | it already owns the frames; `hashlib` is in the standard library, so no dependency was added to hash them |
| the record types and their invariants | `smt-contract/src/evidence.rs` | Axiom A0/A8 — the contract crate performs no I/O and computes no hashes. It *carries* a `ContentHash`; something else produces it |

`PlacementImage` is the reference: kind, `ContentHash`, dimensions, capture time, and the
`PixelScale` any measurement from that frame used. `PlacementProvenanceRecord::images` is
`#[serde(default)]`, so records written before retention existed still read back — an
archive that becomes unreadable at a version boundary is not an archive.

What `validate()` refuses: the all-zero hash (names nothing), the same bytes claimed as two
different frames of one placement, a frame with a zero dimension, and a pixel scale that is
not a positive finite number. An **empty** `images` list is valid and means no frame was
kept; a frame that was captured and could not be stored is
`FaultCode::EvidenceWriteFailure`, which is a stopping fault.

### The archived frame is the clean one

Overlays — crosshairs, reticles, the `DX/DY` status box — are drawn for a human watching
live. The archive stores the **grayscale frame with nothing drawn on it**, because an
archived image has to be re-measurable later and a crosshair burnt into the pixels is a
measurement baked in at capture time.

## Retention

Records are text and are **never deleted**: the whole run history stays readable. Images are
the bulk, so they are capped (2 GiB by default). When the cap is reached the oldest images
belonging **only** to `ok` placements are evicted first; an image referenced by any record
whose outcome is not `ok` is never evicted, however old, because those are the ones anybody
ever goes back to look at.

A record whose image has been evicted **keeps its hash**. Fetching it returns `410 Gone`
with `"image pruned under retention"`, and the review screen says that rather than showing a
broken image — "pruned" and "never existed" are different answers.

## ⚠ What this does not claim

- ⚠ **The bottom camera's `MICRONS_PER_PIXEL` is an approximation nobody has measured on
  this machine.** Every record carries the scale it was computed with and
  `"scale_verified": false`, so a later measured run can be told apart from this one instead
  of the two being averaged together. The UI says so under every micron figure.
- ⚠ **The archive proves what the camera saw.** It says nothing about where the part ended
  up on its own: a `post_place` record from the manual capture button, or from this file's
  other callers, means a camera was pointed at the spot afterwards, not that the placement
  was judged. The one writer that does judge is the AOI (below), and its records say so in
  their outcome and `aoi` body. ⚠ That judgement is verified on synthetic pictures only
  (`docs/AOI.md`).
- ⚠ Nothing here is a safety function. An image is written after the fact and stops nothing.
  The standing residuals are unchanged: single-channel safety wiring, no external device
  monitoring, no guard interlock, and an E-stop that needs a person.

## Endpoints, and what writes to them today

| endpoint | what it does |
|---|---|
| `/api/evidence/capture?cam=&kind=&refdes=&nozzle=&feeder=&seq=&outcome=` | photograph what the camera sees now and bind it to a placement. Every field but `cam` and `kind` is optional and is **omitted** from the record when not supplied, never defaulted — so "nozzle 3" and "nobody said which nozzle" stay different facts |
| `/api/evidence/records?limit=&outcome=&refdes=&nozzle=&feeder=&kind=&cam=` | the review list, newest first |
| `/api/evidence/image/<sha256>` | one archived image; `410` when retention evicted it |
| `/api/evidence/stats` | image count and disk use against the budget |
| `/api/evidence/prune` | apply retention now |

Two callers exist today: the operator's manual capture buttons, and the nozzle-calibration
wizard, which archives the nozzle as the bottom camera saw it at the moment an offset was
accepted — a calibration figure with no picture behind it cannot be argued with six months
later. A capture that fails never blocks the save: the offset is the result, the picture is
evidence about it.

⚠ The placement cycle is **not** a caller, because this software does not run one yet. When
it does, `pick_verify` on every pick and `pick_reject` on every refusal is the Juki
behaviour the owner described, and the endpoint is the one it calls.

### The AOI writes here too (2026-10-28)

`camera_service.py`'s `/api/v2/aoi/inspect` (`docs/AOI.md`) writes, for every part it judges, **both
pictures** (the reference taken on the bare board and the one taken after placing) as JPEGs and one
record: `kind: post_place`, `cam: top`, `refdes`, `evidence_id`, `aoi_job`, the whole result under
`aoi` and the hash of the code that judged. Its outcome is `ok` for a pass, `aoi_fail` for a fail and
`aoi_unknown` for an unknown, so under the retention rule above **the pictures of every failed and
every doubtful part are never evicted**, and only passes can age out. `GET /api/evidence/records?kind=post_place&outcome=aoi_fail`
lists the parts to go and look at. ⚠ An `ok` here means the AOI found a chip of the right shape near the
programmed place on synthetic-tuned thresholds, not that the placement was verified on this machine.

## Re-running the checks

`scripts/test_evidence_archive.py` exercises the store, the index and retention with `cv2`
and the MVS SDK stubbed out, so it runs anywhere:

```sh
python3 -I scripts/test_evidence_archive.py
```

It asserts, among others, that identical frames store once, that a digest which is not a
digest cannot reach the filesystem (`../../etc/passwd` is refused), that **every rejected
part's image survives a forced eviction**, and that a record keeps its hash after its image
is gone.
