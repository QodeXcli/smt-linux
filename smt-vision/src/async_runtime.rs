//! Tokio async concurrency layer for dual-camera calibration and acquisition.
//!
//! Blocking camera grabs, exposure loops, Tenengrad sweeps, and Z-axis settling run on
//! Tokio's blocking thread pool (`spawn_blocking`), while per-camera async locks allow
//! `TopMark` and `BottomComponent` to calibrate in parallel without contending on each
//! other.

#![cfg(feature = "async-runtime")]

use std::collections::HashMap;
use std::sync::{Arc, Mutex as StdMutex};
use std::time::Duration;

use crate::auto_exposure::{run_auto_exposure, AutoExposureConfig, AutoExposureResult};
use crate::autofocus::{run_autofocus, AutofocusConfig, FocusResult};
use crate::camera::CameraId;
use crate::frame::{CancelToken, PixelCamera, StepFocusAxis};
use smt_contract::time::TimePoint;
use tokio::sync::{broadcast, Mutex as AsyncMutex};
use tokio::task::JoinSet;

/// Live status events for HMI / WebSocket consumers.
#[derive(Debug, Clone)]
pub enum VisionEvent {
    /// Auto-exposure + autofocus calibration began for a camera context.
    CalibrationStarted {
        /// Target camera.
        camera: CameraId,
        /// Context key (e.g. `"nozzle:1"`).
        context_id: String,
    },
    /// Calibration completed with converged exposure and step focus.
    CalibrationFinished {
        /// Target camera.
        camera: CameraId,
        /// Context key.
        context_id: String,
        /// Converged exposure, microseconds.
        exposure_us: f64,
        /// Converged Z focus, motor steps.
        focus_z_steps: i64,
    },
    /// Calibration failed or was cancelled.
    CalibrationFailed {
        /// Target camera.
        camera: CameraId,
        /// Context key.
        context_id: String,
        /// Failure summary.
        reason: String,
    },
    /// Software stop / E-stop cancellation was raised across all vision workers.
    CancelledAll,
}

/// Combined result of an AE + AF calibration job.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct CalibrationRunResult {
    /// Auto-exposure outcome (if requested).
    pub exposure: Option<AutoExposureResult>,
    /// Autofocus outcome.
    pub focus: FocusResult,
}

struct CameraSlot {
    camera: Arc<StdMutex<Box<dyn PixelCamera>>>,
    axis: Arc<StdMutex<Box<dyn StepFocusAxis>>>,
    op_lock: Arc<AsyncMutex<()>>,
}

/// Concurrent manager coordinating `TopMark` and `BottomComponent` jobs under Tokio.
pub struct VisionManager {
    slots: HashMap<CameraId, CameraSlot>,
    cancel: CancelToken,
    events_tx: broadcast::Sender<VisionEvent>,
}

impl VisionManager {
    /// Create a manager sharing a cooperative [`CancelToken`].
    #[must_use]
    pub fn new(cancel: CancelToken) -> Self {
        let (events_tx, _) = broadcast::channel(64);
        Self { slots: HashMap::new(), cancel, events_tx }
    }

    /// Register one camera and its focus axis.
    pub fn register(
        &mut self,
        id: CameraId,
        camera: Box<dyn PixelCamera>,
        axis: Box<dyn StepFocusAxis>,
    ) {
        self.slots.insert(
            id,
            CameraSlot {
                camera: Arc::new(StdMutex::new(camera)),
                axis: Arc::new(StdMutex::new(axis)),
                op_lock: Arc::new(AsyncMutex::new(())),
            },
        );
    }

    /// Subscribe to live calibration events.
    #[must_use]
    pub fn subscribe(&self) -> broadcast::Receiver<VisionEvent> {
        self.events_tx.subscribe()
    }

    /// Cancel all in-flight vision and Z-focus loops immediately.
    ///
    /// ⚠ Software cancellation only; does not replace the physical E-stop.
    pub fn cancel_all(&self) {
        self.cancel.cancel();
        let _ = self.events_tx.send(VisionEvent::CancelledAll);
    }

    /// Run auto-exposure (optional) followed by autofocus on one camera inside
    /// `spawn_blocking`, guarded by a per-camera async lock and hard timeout.
    ///
    /// # Errors
    /// Describes unregistered camera, cancellation, timeout, or AE/AF failure.
    pub async fn calibrate_camera(
        &self,
        camera: CameraId,
        context_id: String,
        ae_cfg: Option<AutoExposureConfig>,
        af_cfg: AutofocusConfig,
        timeout: Duration,
    ) -> Result<CalibrationRunResult, String> {
        if self.cancel.is_cancelled() {
            return Err("cancelled".to_owned());
        }
        let slot =
            self.slots.get(&camera).ok_or_else(|| format!("camera {camera:?} not registered"))?;

        let _guard = slot.op_lock.lock().await;
        let _ = self
            .events_tx
            .send(VisionEvent::CalibrationStarted { camera, context_id: context_id.clone() });

        let cam_arc = Arc::clone(&slot.camera);
        let axis_arc = Arc::clone(&slot.axis);
        let cancel = self.cancel.clone();

        let worker =
            tokio::task::spawn_blocking(move || -> Result<CalibrationRunResult, String> {
                let mut cam = cam_arc.lock().map_err(|_| "camera mutex poisoned".to_owned())?;
                let mut axis = axis_arc.lock().map_err(|_| "axis mutex poisoned".to_owned())?;
                let origin = std::time::Instant::now();
                let mut now_fn = || {
                    let ns = u64::try_from(origin.elapsed().as_nanos()).unwrap_or(u64::MAX);
                    TimePoint::from_nanos(ns)
                };

                let exposure = match ae_cfg {
                    Some(ref cfg) => Some(
                        run_auto_exposure(cam.as_mut(), &cancel, cfg, &mut now_fn)
                            .map_err(|e| format!("auto-exposure failed: {e:?}"))?,
                    ),
                    None => None,
                };

                let focus =
                    run_autofocus(cam.as_mut(), axis.as_mut(), &cancel, &af_cfg, &mut now_fn)
                        .map_err(|e| format!("autofocus failed: {e:?}"))?;

                Ok(CalibrationRunResult { exposure, focus })
            });

        let outcome = match tokio::time::timeout(timeout, worker).await {
            Ok(Ok(res)) => res,
            Ok(Err(join_err)) => Err(format!("vision worker join error: {join_err}")),
            Err(_) => {
                self.cancel.cancel();
                Err(format!("calibration on {camera:?} timed out after {timeout:?}"))
            }
        };

        match &outcome {
            Ok(res) => {
                let exp = res.exposure.map_or(0.0, |e| e.exposure_us);
                let _ = self.events_tx.send(VisionEvent::CalibrationFinished {
                    camera,
                    context_id,
                    exposure_us: exp,
                    focus_z_steps: res.focus.best_z_steps,
                });
            }
            Err(reason) => {
                let _ = self.events_tx.send(VisionEvent::CalibrationFailed {
                    camera,
                    context_id,
                    reason: reason.clone(),
                });
            }
        }
        outcome
    }

    /// Calibrate multiple distinct cameras concurrently (e.g. `TopMark` + `BottomComponent`).
    ///
    /// # Errors
    /// Aborts remaining tasks and returns the first failure.
    pub async fn calibrate_parallel(
        self: &Arc<Self>,
        jobs: Vec<(CameraId, String, Option<AutoExposureConfig>, AutofocusConfig)>,
        timeout_per_camera: Duration,
    ) -> Result<HashMap<CameraId, CalibrationRunResult>, String> {
        let mut set = JoinSet::new();
        for (cam, ctx, ae, af) in jobs {
            let mgr = Arc::clone(self);
            set.spawn(async move {
                let res = mgr.calibrate_camera(cam, ctx, ae, af, timeout_per_camera).await;
                (cam, res)
            });
        }

        let mut out = HashMap::new();
        while let Some(joined) = set.join_next().await {
            match joined {
                Ok((cam, Ok(res))) => {
                    out.insert(cam, res);
                }
                Ok((_cam, Err(e))) => {
                    self.cancel.cancel();
                    set.abort_all();
                    return Err(e);
                }
                Err(je) => {
                    self.cancel.cancel();
                    set.abort_all();
                    return Err(je.to_string());
                }
            }
        }
        Ok(out)
    }
}
