# Rayon Performance Review & Camera Calibration Optimization

## Rayon in Parallel Processing (SMT Vision Context)

**When Rayon helps:**
- Matching multiple independent models on the same image (par_iter over models).
- Processing several pyramid levels that are independent.
- Batch of placements when motion is not the bottleneck (rare in real-time place).

**Overhead considerations:**
- Rayon work-stealing has low overhead for tasks > ~1-2 ms.
- For tiny ROIs (typical SMT), single-model match is often < 5 ms; parallelizing one match rarely wins.
- Best use: parallelize across *models* or *independent ROIs* after the image is captured.
- Thread budget: leave cores for the async runtime and motion controller.

**Recommendation:**
Keep Rayon inside the matcher for multi-model cases. For single-model board scan, sequential is often faster and simpler. Use spawn_blocking so the async runtime stays free.

## Camera Calibration Optimization for Higher Accuracy

Current affine (mm ↔ px) is good; improvements for higher precision:

1. **Nine-point or grid calibration** instead of simple scale.
2. **Sub-pixel fiducial / circle finding** (fit ellipse or intensity centroid).
3. **Residual check**: after transform, re-project known points and require residual < 0.1 px.
4. **Per-camera + per-nozzle** offsets (top camera vs bottom).
5. **Temperature / focus compensation** if the machine has thermal drift.
6. **Store calibration as typed Evidence** so the supervisor can refuse to run if residual is too high.

Recommended flow:
- Capture calibration target (or board fiducials).
- Detect centers at sub-pixel.
- Compute affine / homography.
- Validate residual.
- Persist calibration + residual proof.

This raises placement accuracy for 0201 / 01005 without GPU.
