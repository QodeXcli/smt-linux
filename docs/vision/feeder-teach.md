# Feeder Teach Mechanism

## User Flow
1. Select **nozzle number** and **feeder number** in the UI.
2. System moves the selected nozzle over the feeder (using stored approximate coordinates).
3. Top camera captures the pick location.
4. Clarity auto-tune runs.
5. Shape matching (or simple center detection) finds the exact component center in the pocket.
6. UI shows the precise pick point with overlay (crosshair + residual).
7. If offset is too large → user clicks "Calibrate" → new offset is computed and temporarily stored.
8. User clicks "Test Pick" → dry or real pick is performed and verified.
9. User clicks "Save" → calibrated pick coordinates + Evidence are persisted for that (nozzle, feeder) pair.

## Architecture
- Teach API endpoints:
  - `POST /teach/feeder/select` { nozzle_id, feeder_id }
  - `POST /teach/feeder/capture`
  - `POST /teach/feeder/calibrate`
  - `POST /teach/feeder/test`
  - `POST /teach/feeder/save`
- Uses existing ClarityEngine, ShapeBasedMatcher (or dedicated pocket center finder), and ModelStore.
- Evidence includes ClarityProof + MatchEvidence + residual.
- Stored as FeederPickCalibration { nozzle_id, feeder_id, x_mm, y_mm, residual, timestamp }.

This closes the original feeder calibration gap.
