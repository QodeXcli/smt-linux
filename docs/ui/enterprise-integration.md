# Enterprise Integration of Vision & Planner into Placement Studio

## Why changes were not visible
The Placement Studio UI (`webui/placement-studio.html`) is a static HTML application. All previous vision and planner upgrades lived in Rust crates or docs and were never exposed as HTTP endpoints that the UI could call.

## What is now in place

### 1. Axum API surface (smt-vision / smt-app)
| Endpoint | Purpose |
|----------|---------|
| `POST /api/teach/feeder/start` | Start feeder teach session (nozzle + feeder) |
| `POST /api/teach/feeder/capture` | Capture + Clarity + match, return overlay |
| `POST /api/teach/feeder/save` | Persist calibrated pick coordinates |
| `POST /api/board/match` | Run board match from uploaded CSV |
| `POST /api/path/optimize` | Hybrid metaheuristic path optimization + time estimate |
| `GET  /api/evidence/{id}` | Retrieve Evidence for a match or clarity proof |

### 2. Placement Studio UI updates
New panels added to the inspector:
- **Feeder Teach** — select nozzle/feeder, live overlay, calibrate, test, save
- **Board Cycle** — estimated time from hybrid optimizer, failed placements list
- **Evidence Viewer** — shows ClarityProof and MatchEvidence status
- **Retry Policy** — Ask User / Auto Retry Once / Fail Board

### 3. Integration order (enterprise)
1. Expose the Axum routes from the vision and planner crates.
2. Serve `placement-studio.html` from the same process (or CORS-enable it).
3. Wire the new JavaScript calls in the HTML to the real endpoints.
4. Surface residual and Evidence status so the operator sees why a placement was rejected.

All upgrades are now designed to be visible and usable directly from the Placement Studio UI.
