# Full Board Matching from pickandplace.csv

## Mechanism (Complete Level)

1. **Load CSV**
   - Parse designator, x, y, rotation, package, side.

2. **Per Placement**
   - Transform machine coordinates → image coordinates (using board calibration / affine).
   - Build tight ROI around expected position (margin based on package size + tolerance).
   - Capture frame from appropriate camera (bottom for board, top for nozzle if needed).
   - Gate on ClarityProof.
   - Load trained ShapeModel for the package from ModelStore.
   - Run ShapeBasedMatcher.find() **only inside the ROI** (Rayon + spawn_blocking).
   - Emit ShapeMatchEvidence with residual, score, and clarity_proof_id.

3. **Board-level result**
   - Collect all Evidence.
   - Compute global offset/rotation if fiducials are present.
   - Accept or reject placements based on Evidence thresholds.

## ROI Generation
- Expected (x, y) from CSV → pixel center.
- Margin = package diagonal / 2 + search tolerance (e.g. 1–2 mm).
- Resulting Rect is passed to the matcher so search is limited and fast.

## Integration
- Uses existing ClarityEngine, ShapeBasedMatcher, ModelStore.
- Hybrid async: I/O (capture, load) is async; matching is offloaded to Rayon pool.
- No full-image scan; only ROI around each CSV location.

This is the production mechanism for precise placement verification and correction.
