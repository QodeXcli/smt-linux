//! Dual-camera MJPEG service replacing `camera_service.py` (port 8082).
//!
//! The Python prototype's behaviour, reimplemented in Rust on the pure-Rust vision
//! stack (`smt-vision` traits + the quarantined `smt-vision-ffi` driver):
//!
//! * Two cameras by serial only — top mark `MV-CB060-10GM-S-W` (`DA6699970`, GigE)
//!   and bottom fly-vision `MV-CU013-A0UM` (`DA5607758`, USB3) — each with its own
//!   reconnecting capture loop (`grab_fresh_frame`, software trigger).
//! * MJPEG streams `/stream/top`, `/stream/bottom`, `/stream/calib`
//!   (`multipart/x-mixed-replace; boundary=frame`, ~25 fps), snapshots
//!   `/snapshot/top` and `/snapshot/bottom` (latest JPEG, or 503 while offline).
//! * Nozzle auto-centering on the bottom camera's calibration zoom (`/stream/calib`
//!   and `/api/vision/nozzle-center`): centre crop → threshold → largest dark blob
//!   near the centre → offset in microns (`MICRONS_PER_PIXEL`) + concentric
//!   10/25/50/100 µm reticle rings.
//! * LED control `/api/camera/light?cam=upper|lower|both&state=0|1` through the
//!   [`MachineRouter`](smt_link::topology::MachineRouter) (`1025q/k` on head `:2000`,
//!   `10190q/k` on gantry `:1000`), and `/status` + `/health` JSON.
//! * Admin Teach panel at `GET /admin` (`webui/admin-teach.html`) with the
//!   `/api/admin/*` endpoints from [`crate::admin_api`]: armed-session motion
//!   (jog, click-to-center, nozzle stamp calibration, feeder dry-hover /
//!   verify-pick / auto-nudge, board fiducials, dry-verify, trial-place) and
//!   unconditional `POST /api/admin/stop-all`. See the safety section below.
//!
//! # Deliberate deviations from the Python prototype
//!
//! * **No text overlays.** The prototype draws status text onto the video
//!   (`"DX: … um"`, `"0201 ALIGNED"`). Pure Rust has no font rasterizer without a
//!   new dependency, and a font is not worth the weight here: the same values are
//!   served as JSON (`/api/vision/nozzle-center`, `/status`). Rings, crosshair and
//!   the status box are drawn; text is not.
//! * **No OpenCV.** Resize is bilinear in pure Rust; the tip detector is threshold
//!   + connected components (the prototype's `findContours` + `minEnclosingCircle`
//!   equivalent); JPEG comes from the pure-Rust `jpeg-encoder` crate.
//! * **Micron scale is the prototype's unvalidated constant** (`3.75 µm/px`). The
//!   `.tup` calibration scales in `docs/camera-integration.md` disagree with it
//!   (~36 µm/px for the bottom camera) — the calibration run must settle which is
//!   right; until then the service reproduces the prototype's numbers and the
//!   offset is observation, never a motion correction.
//! * **The router is the fitted three-controller topology.** The service builds a
//!   `MachineRouter::new(ThreeControllerZmc303x, …)` with the real `ZmcDriver`, so
//!   it refuses to start without both vendor SDKs — correct on the machine host,
//!   loud everywhere else.
//!
//! # ⚠ Safety
//!
//! This service streams pixels and switches LEDs — and, through the Admin Teach
//! API (`/api/admin/*`, panel at `GET /admin`), it now also **moves the machine**
//! (gantry jogs, Z lifts, valve opens, trial-place). That motion is gated behind
//! an armed operator session (`POST /api/admin/session/arm` with an explicit
//! acknowledgement of `SafetyResidual::AS_BUILT`) with a 15-minute idle deadman,
//! and every Z bound is the two-sided check `deepest_safe_z_steps <= target <= 0`.
//! `POST /api/admin/stop-all` bypasses the session, cancels the token, fans stop
//! out to all three controllers, and disarms. The admin API has **no
//! authentication**: it binds `127.0.0.1:8082` by default (loopback-only; pass
//! `--bind` to open it explicitly) — never expose this port beyond the
//! machine's own network. See `docs/SAFETY-RESIDUALS.md` 2026-11-30 before
//! opening it to anyone.

use std::collections::HashMap;
use std::io;
use std::net::Ipv4Addr;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use rusqlite::Connection;
use smt_calibration::bank_store::BankStore;
use smt_contract::time::TimePoint;
use smt_link::topology::{MachineRouter, MachineTopology};
use smt_link::udp::MachineLink;
use smt_vision::admin_store::{
    load_camera_affine_calibration, migrate_to_v3, CameraAffineCalibration, PlacementSettings,
};
use smt_vision::camera::{CameraError, CameraId};
use smt_vision::frame::{CancelToken, GrayFrame, PixelCamera};
use smt_vision_ffi::MvsCamera;
use smt_zmc_ffi::{ZmcConfig, ZmcDriver};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::{TcpListener, TcpStream};

use crate::admin_api::{
    AdminState, ArmSessionReq, AutofocusReq, BoardFiducialAlignReq, CalibrationSaveReq,
    ClickCenterReq, DryHoverReq, FeederNudgeReq, JogReq, MoveToBottomCamReq, NinePointSaveReq,
    PartReleaseReq, SetCamCenterReq, StampCalibrateReq, TrialPlaceReq, VerifyPadReq, VerifyPickReq,
};

/// Default HTTP port (same as `camera_service.py`).
pub const DEFAULT_PORT: u16 = 8082;

/// Default bind address: loopback only. The admin API has no authentication
/// and can move the machine once armed, so the service never listens on the
/// LAN unless the operator passes an explicit `--bind` address.
pub const DEFAULT_BIND: Ipv4Addr = Ipv4Addr::new(127, 0, 0, 1);

/// Default gantry board address (LED + feeders).
pub const DEFAULT_GANTRY_IP: Ipv4Addr = Ipv4Addr::new(192, 168, 1, 116);
/// Default head board address (LED + Z/R/valves).
pub const DEFAULT_HEAD_IP: Ipv4Addr = Ipv4Addr::new(192, 168, 2, 116);
/// Default ZMC303X address (`query-zmc.ps1`).
pub const DEFAULT_ZMC_IP: Ipv4Addr = Ipv4Addr::new(192, 168, 0, 11);

/// Optical scale from the Python prototype (`MICRONS_PER_PIXEL = 3.75`).
///
/// ⚠ Unvalidated legacy constant — see the module docs. The `.tup` scales disagree.
pub const MICRONS_PER_PIXEL: f64 = 3.75;

/// Preview sizes (same as the prototype's `cv2.resize` targets).
const TOP_PREVIEW_W: u32 = 960;
const TOP_PREVIEW_H: u32 = 640;
const BOTTOM_PREVIEW_W: u32 = 640;
const BOTTOM_PREVIEW_H: u32 = 512;
/// Calibration zoom crop (prototype: 400×320 centre crop → 640×512).
const CALIB_CROP_W: u32 = 400;
const CALIB_CROP_H: u32 = 320;

/// Tip-detector tuning, from the prototype (`threshold 45`, area 300–50000,
/// centre distance < 180 px, 0201-aligned within ±15 µm).
const TIP_THRESHOLD: u8 = 45;
const TIP_MIN_AREA: usize = 300;
const TIP_MAX_AREA: usize = 50_000;
const TIP_MAX_CENTER_DIST_PX: f64 = 180.0;
const TIP_ALIGNED_UM: f64 = 15.0;

/// Maximum POST body accepted by the admin API (64 KiB — JSON DTOs only).
const MAX_REQUEST_BODY_BYTES: usize = 64 * 1024;
/// Maximum total request bytes (headers + body) read before refusing.
const MAX_REQUEST_BYTES: usize = 72 * 1024;
/// Maximum age of a camera frame an admin handler may act on (stamp-calibrate,
/// verify-pick, trial-place). Stale or absent frames refuse outright.
const ADMIN_FRAME_MAX_AGE: Duration = Duration::from_secs(2);

/// Service configuration (CLI flags).
#[derive(Debug, Clone)]
pub struct CameraServiceConfig {
    /// Bind address for the HTTP listener (loopback by default; see
    /// [`DEFAULT_BIND`]). The admin API has no authentication, so opening
    /// this to the LAN must be an explicit operator decision.
    pub bind: Ipv4Addr,
    /// HTTP port.
    pub port: u16,
    /// Gantry board IPv4 (LED + feeders).
    pub gantry_ip: Ipv4Addr,
    /// Head board IPv4 (LED + Z/R/valves).
    pub head_ip: Ipv4Addr,
    /// ZMC303X IPv4 (topology router backend).
    pub zmc_ip: Ipv4Addr,
    /// SQLite store for the feeder bank + v3 admin tables (`calibration.db`).
    pub store: PathBuf,
    /// Machine XY workspace soft limits, when configured. `None` refuses all
    /// admin XY motion — no default envelope is invented.
    pub xy_limits_mm: Option<((f64, f64), (f64, f64))>,
    /// Gantry XY where a nozzle sits over the `BottomComponent` camera, when
    /// taught. `None` refuses verify-pick and trial-place.
    pub bottom_cam_center_xy_mm: Option<(f64, f64)>,
}

impl Default for CameraServiceConfig {
    fn default() -> Self {
        Self {
            bind: DEFAULT_BIND,
            port: DEFAULT_PORT,
            gantry_ip: DEFAULT_GANTRY_IP,
            head_ip: DEFAULT_HEAD_IP,
            zmc_ip: DEFAULT_ZMC_IP,
            store: PathBuf::from("calibration.db"),
            xy_limits_mm: None,
            bottom_cam_center_xy_mm: None,
        }
    }
}

/// Nozzle-tip offset measured on the bottom camera's calibration zoom.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct NozzleOffset {
    /// A tip was found near the centre.
    pub detected: bool,
    /// Horizontal offset, microns (+ = tip right of centre).
    pub dx_um: f64,
    /// Vertical offset, microns (+ = tip below centre).
    pub dy_um: f64,
    /// Tip radius, microns.
    pub radius_um: f64,
}

impl Default for NozzleOffset {
    fn default() -> Self {
        Self { detected: false, dx_um: 0.0, dy_um: 0.0, radius_um: 0.0 }
    }
}

/// Per-camera shared state: the latest JPEGs, liveness, and (bottom) tip offset.
#[derive(Default)]
struct CameraSlot {
    /// A capture loop is currently delivering frames.
    online: bool,
    /// Frames delivered in the last second.
    fps: u32,
    /// LED ring state (last commanded).
    light: bool,
    /// Latest preview JPEG.
    frame: Option<Arc<Vec<u8>>>,
    /// Latest calibration-zoom JPEG (bottom camera only).
    calib_frame: Option<Arc<Vec<u8>>>,
    /// Latest tip measurement (bottom camera only).
    offset: NozzleOffset,
    /// Latest raw `Mono8` frame + arrival time, for the admin handlers
    /// (stamp-calibrate, verify-pick, trial-place). Frames older than
    /// [`ADMIN_FRAME_MAX_AGE`] are refused by the dispatcher.
    raw: Option<(Arc<GrayFrame>, Instant)>,
}

/// Shared service state.
#[derive(Default)]
struct SharedState {
    /// Top-mark camera slot.
    top: CameraSlot,
    /// Bottom fly-vision camera slot.
    bottom: CameraSlot,
}

/// Read the shared state, tolerating a poisoned lock (a panicked capture loop must
/// not take the HTTP server down with it).
fn read_state(state: &RwLock<SharedState>) -> std::sync::RwLockReadGuard<'_, SharedState> {
    state.read().unwrap_or_else(|e| e.into_inner())
}

/// Write the shared state, tolerating a poisoned lock.
fn write_state(state: &RwLock<SharedState>) -> std::sync::RwLockWriteGuard<'_, SharedState> {
    state.write().unwrap_or_else(|e| e.into_inner())
}

// ---------------------------------------------------------------------------
// Pure image processing (no I/O; unit-tested below)
// ---------------------------------------------------------------------------

/// Bilinear downscale of a `Mono8` buffer (`sw`×`sh` → `tw`×`th`).
///
/// Returns an empty vector for a zero target size.
#[must_use]
pub fn downscale_bilinear(src: &[u8], sw: u32, sh: u32, tw: u32, th: u32) -> Vec<u8> {
    if tw == 0 || th == 0 || sw == 0 || sh == 0 {
        return Vec::new();
    }
    let mut out = vec![0u8; (tw * th) as usize];
    let scale_x = f64::from(sw) / f64::from(tw);
    let scale_y = f64::from(sh) / f64::from(th);
    for oy in 0..th {
        for ox in 0..tw {
            let sx = (f64::from(ox) + 0.5).mul_add(scale_x, -0.5);
            let sy = (f64::from(oy) + 0.5).mul_add(scale_y, -0.5);
            let v = sample_bilinear(src, sw, sh, sx, sy);
            if let Some(slot) = out.get_mut((oy * tw + ox) as usize) {
                *slot = v;
            }
        }
    }
    out
}

/// Bilinear sample of a `Mono8` buffer at fractional coordinates, clamped to the
/// edges (0 outside the buffer is impossible: coordinates are clamped first).
fn sample_bilinear(src: &[u8], sw: u32, sh: u32, x: f64, y: f64) -> u8 {
    let x = x.clamp(0.0, f64::from(sw.saturating_sub(1)));
    let y = y.clamp(0.0, f64::from(sh.saturating_sub(1)));
    let x0 = x.floor() as u32;
    let y0 = y.floor() as u32;
    let x1 = (x0 + 1).min(sw - 1);
    let y1 = (y0 + 1).min(sh - 1);
    let dx = x - f64::from(x0);
    let dy = y - f64::from(y0);
    let at =
        |xx: u32, yy: u32| -> f64 { f64::from(*src.get((yy * sw + xx) as usize).unwrap_or(&0)) };
    let top = at(x0, y0) + dx * (at(x1, y0) - at(x0, y0));
    let bot = at(x0, y1) + dx * (at(x1, y1) - at(x0, y1));
    (top + dy * (bot - top)).round().clamp(0.0, 255.0) as u8
}

/// Expand `Mono8` to `RGB8` (grey → `(v, v, v)`).
#[must_use]
pub fn mono_to_rgb(gray: &[u8]) -> Vec<u8> {
    let mut rgb = Vec::with_capacity(gray.len() * 3);
    for &v in gray {
        rgb.push(v);
        rgb.push(v);
        rgb.push(v);
    }
    rgb
}

/// A small RGB drawing surface over a `Vec<u8>` buffer (bounds-checked, no slice
/// indexing — the workspace lints forbid it in safe code).
struct Canvas<'a> {
    rgb: &'a mut [u8],
    w: u32,
    h: u32,
}

impl Canvas<'_> {
    /// Set one pixel, bounds-checked (out-of-range writes are silently dropped).
    fn set(&mut self, x: i32, y: i32, color: (u8, u8, u8)) {
        if x < 0 || y < 0 || x >= self.w as i32 || y >= self.h as i32 {
            return;
        }
        let idx = ((y as u32 * self.w + x as u32) * 3) as usize;
        if let Some(px) = self.rgb.get_mut(idx..idx + 3) {
            for (slot, v) in px.iter_mut().zip([color.0, color.1, color.2]) {
                *slot = v;
            }
        }
    }

    /// Bresenham line.
    fn line(&mut self, mut x0: i32, mut y0: i32, x1: i32, y1: i32, color: (u8, u8, u8)) {
        let dx = (x1 - x0).abs();
        let sx = if x0 < x1 { 1 } else { -1 };
        let dy = -(y1 - y0).abs();
        let sy = if y0 < y1 { 1 } else { -1 };
        let mut err = dx + dy;
        loop {
            self.set(x0, y0, color);
            if x0 == x1 && y0 == y1 {
                break;
            }
            let e2 = 2 * err;
            if e2 >= dy {
                err += dy;
                x0 += sx;
            }
            if e2 <= dx {
                err += dx;
                y0 += sy;
            }
        }
    }

    /// Midpoint circle outline.
    fn circle(&mut self, cx: i32, cy: i32, r: i32, color: (u8, u8, u8)) {
        if r <= 0 {
            return;
        }
        let mut x = 0;
        let mut y = r;
        let mut d = 3 - 2 * r;
        while y >= x {
            for (px, py) in [
                (cx + x, cy + y),
                (cx - x, cy + y),
                (cx + x, cy - y),
                (cx - x, cy - y),
                (cx + y, cy + x),
                (cx - y, cy + x),
                (cx + y, cy - x),
                (cx - y, cy - x),
            ] {
                self.set(px, py, color);
            }
            x += 1;
            if d > 0 {
                y -= 1;
                d += 4 * (x - y) + 10;
            } else {
                d += 4 * x + 6;
            }
        }
    }

    /// Rectangle outline.
    fn rect(&mut self, x0: i32, y0: i32, x1: i32, y1: i32, color: (u8, u8, u8)) {
        self.line(x0, y0, x1, y0, color);
        self.line(x1, y0, x1, y1, color);
        self.line(x1, y1, x0, y1, color);
        self.line(x0, y1, x0, y0, color);
    }

    /// Filled rectangle.
    fn fill_rect(&mut self, x0: i32, y0: i32, x1: i32, y1: i32, color: (u8, u8, u8)) {
        for y in y0.max(0)..=y1.min(self.h as i32 - 1) {
            for x in x0.max(0)..=x1.min(self.w as i32 - 1) {
                self.set(x, y, color);
            }
        }
    }
}

/// Encode an `RGB8` buffer as JPEG.
fn encode_jpeg_rgb(rgb: &[u8], w: u16, h: u16, quality: u8) -> Result<Vec<u8>, String> {
    let mut buf = Vec::new();
    let encoder = jpeg_encoder::Encoder::new(&mut buf, quality);
    encoder
        .encode(rgb, w, h, jpeg_encoder::ColorType::Rgb)
        .map_err(|e| format!("JPEG encode failed: {e}"))?;
    Ok(buf)
}

/// Crop the centre `cw`×`ch` region of a `Mono8` frame.
#[must_use]
pub fn center_crop(frame: &GrayFrame, cw: u32, ch: u32) -> Vec<u8> {
    let (sw, sh) = (frame.width(), frame.height());
    let x0 = sw.saturating_sub(cw) / 2;
    let y0 = sh.saturating_sub(ch) / 2;
    let mut out = Vec::with_capacity((cw * ch) as usize);
    for y in y0..(y0 + ch).min(sh) {
        for x in x0..(x0 + cw).min(sw) {
            out.push(frame.pixel(x, y).unwrap_or(0));
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Tip detection + frame rendering
// ---------------------------------------------------------------------------

/// The largest dark blob near the centre of a greyscale buffer, if any.
///
/// Mirrors the prototype: threshold (dark → foreground) → connected components →
/// the blob with the largest area inside 300–50000 px and within 180 px of the
/// centre wins. Returns `(centroid_x, centroid_y, radius_px, area_px)`.
fn find_tip_blob(gray: &[u8], w: u32, h: u32) -> Option<(f64, f64, f64, usize)> {
    let n = (w * h) as usize;
    if gray.len() < n {
        return None;
    }
    let cx = f64::from(w) / 2.0;
    let cy = f64::from(h) / 2.0;
    let mut visited = vec![false; n];
    let mut best: Option<(f64, f64, f64, usize)> = None;
    for i in 0..n {
        let foreground = gray.get(i).is_some_and(|&v| v <= TIP_THRESHOLD);
        if visited.get(i).copied().unwrap_or(true) || !foreground {
            continue;
        }
        // Flood-fill one connected component (8-connected, explicit stack).
        let mut stack = vec![i];
        if let Some(slot) = visited.get_mut(i) {
            *slot = true;
        }
        let mut sum_x: u64 = 0;
        let mut sum_y: u64 = 0;
        let mut area: usize = 0;
        let mut px: Vec<(u32, u32)> = Vec::new();
        while let Some(p) = stack.pop() {
            let x = (p as u32) % w;
            let y = (p as u32) / w;
            sum_x += u64::from(x);
            sum_y += u64::from(y);
            area += 1;
            px.push((x, y));
            for dy in -1i32..=1 {
                for dx in -1i32..=1 {
                    if dx == 0 && dy == 0 {
                        continue;
                    }
                    let nx = x as i32 + dx;
                    let ny = y as i32 + dy;
                    if nx < 0 || ny < 0 || nx >= w as i32 || ny >= h as i32 {
                        continue;
                    }
                    let np = (ny as u32 * w + nx as u32) as usize;
                    let unvisited = !visited.get(np).copied().unwrap_or(true);
                    let fg = gray.get(np).is_some_and(|&v| v <= TIP_THRESHOLD);
                    if unvisited && fg {
                        if let Some(slot) = visited.get_mut(np) {
                            *slot = true;
                        }
                        stack.push(np);
                    }
                }
            }
        }
        if !(TIP_MIN_AREA..=TIP_MAX_AREA).contains(&area) {
            continue;
        }
        let bcx = sum_x as f64 / area as f64;
        let bcy = sum_y as f64 / area as f64;
        let dist = ((bcx - cx).powi(2) + (bcy - cy).powi(2)).sqrt();
        if dist > TIP_MAX_CENTER_DIST_PX {
            continue;
        }
        let radius = px
            .iter()
            .map(|&(x, y)| ((f64::from(x) - bcx).powi(2) + (f64::from(y) - bcy).powi(2)).sqrt())
            .fold(0.0f64, f64::max);
        if best.as_ref().map_or(true, |(_, _, _, best_area)| area > *best_area) {
            best = Some((bcx, bcy, radius, area));
        }
    }
    best
}

/// Detect the nozzle tip in a bottom-camera frame's calibration crop.
///
/// Returns the offset in microns (prototype's `MICRONS_PER_PIXEL` scale) and the
/// tip radius. `None` when no blob is found.
///
/// The crop holds ORIGINAL sensor pixels, so one crop pixel is one
/// `MICRONS_PER_PIXEL` — the prototype's `scale_factor = 400/640` only undoes its
/// own upscale to the 640-wide preview before reading the centroid. Do NOT
/// multiply by the scale here (that would undershoot the offset by 1.6×).
#[must_use]
pub fn detect_nozzle_tip(frame: &GrayFrame) -> Option<NozzleOffset> {
    let crop = center_crop(frame, CALIB_CROP_W, CALIB_CROP_H);
    let (bcx, bcy, radius, _) = find_tip_blob(&crop, CALIB_CROP_W, CALIB_CROP_H)?;
    let ccx = f64::from(CALIB_CROP_W) / 2.0;
    let ccy = f64::from(CALIB_CROP_H) / 2.0;
    Some(NozzleOffset {
        detected: true,
        dx_um: (bcx - ccx) * MICRONS_PER_PIXEL,
        dy_um: (bcy - ccy) * MICRONS_PER_PIXEL,
        radius_um: radius * MICRONS_PER_PIXEL,
    })
}

/// Render a top-camera frame as a preview JPEG (960×640, green crosshair + orange
/// fiducial circle, like the prototype).
fn render_top(frame: &GrayFrame) -> Result<Vec<u8>, String> {
    let small = downscale_bilinear(
        frame.pixels(),
        frame.width(),
        frame.height(),
        TOP_PREVIEW_W,
        TOP_PREVIEW_H,
    );
    let mut rgb = mono_to_rgb(&small);
    let (w, h) = (TOP_PREVIEW_W as i32, TOP_PREVIEW_H as i32);
    let cx = w / 2;
    let cy = h / 2;
    let mut canvas = Canvas { rgb: &mut rgb, w: TOP_PREVIEW_W, h: TOP_PREVIEW_H };
    canvas.line(cx - 25, cy, cx + 25, cy, (120, 255, 0));
    canvas.line(cx, cy - 25, cx, cy + 25, (120, 255, 0));
    canvas.circle(cx, cy, 12, (255, 200, 0));
    canvas.circle(cx, cy, 4, (255, 200, 0));
    encode_jpeg_rgb(&rgb, TOP_PREVIEW_W as u16, TOP_PREVIEW_H as u16, 80)
}

/// Render a bottom-camera frame as a preview JPEG (640×512, crosshair + circle).
fn render_bottom(frame: &GrayFrame) -> Result<Vec<u8>, String> {
    let small = downscale_bilinear(
        frame.pixels(),
        frame.width(),
        frame.height(),
        BOTTOM_PREVIEW_W,
        BOTTOM_PREVIEW_H,
    );
    let mut rgb = mono_to_rgb(&small);
    let (w, h) = (BOTTOM_PREVIEW_W as i32, BOTTOM_PREVIEW_H as i32);
    let cx = w / 2;
    let cy = h / 2;
    let mut canvas = Canvas { rgb: &mut rgb, w: BOTTOM_PREVIEW_W, h: BOTTOM_PREVIEW_H };
    canvas.line(cx - 20, cy, cx + 20, cy, (0, 255, 0));
    canvas.line(cx, cy - 20, cx, cy + 20, (0, 255, 0));
    canvas.circle(cx, cy, 12, (0, 255, 255));
    encode_jpeg_rgb(&rgb, BOTTOM_PREVIEW_W as u16, BOTTOM_PREVIEW_H as u16, 80)
}

/// Render the bottom-camera calibration zoom (400×320 centre crop → 640×512)
/// with reticle rings at 10/25/50/100 µm and a status box.
///
/// The tip marker + offset text of the prototype are NOT drawn: no font rasterizer
/// in pure Rust (see module docs); the numbers are served via JSON.
fn render_calib(frame: &GrayFrame, offset: Option<NozzleOffset>) -> Result<Vec<u8>, String> {
    let crop = center_crop(frame, CALIB_CROP_W, CALIB_CROP_H);
    let small =
        downscale_bilinear(&crop, CALIB_CROP_W, CALIB_CROP_H, BOTTOM_PREVIEW_W, BOTTOM_PREVIEW_H);
    let mut rgb = mono_to_rgb(&small);
    let (w, h) = (BOTTOM_PREVIEW_W as i32, BOTTOM_PREVIEW_H as i32);
    let cx = w / 2;
    let cy = h / 2;
    let mut canvas = Canvas { rgb: &mut rgb, w: BOTTOM_PREVIEW_W, h: BOTTOM_PREVIEW_H };
    canvas.line(cx - 20, cy, cx + 20, cy, (0, 255, 0));
    canvas.line(cx, cy - 20, cx, cy + 20, (0, 255, 0));
    // Reticle rings: prototype's px_per_um = 1 / (3.75 / 1.6) ≈ 0.4267.
    let zoom_scale = f64::from(BOTTOM_PREVIEW_W) / f64::from(CALIB_CROP_W);
    let px_per_um = 1.0 / (MICRONS_PER_PIXEL / zoom_scale);
    for (radius_um, color) in [
        (10.0, (100, 255, 0)),
        (25.0, (255, 220, 0)),
        (50.0, (255, 150, 0)),
        (100.0, (255, 100, 150)),
    ] {
        let r = (radius_um * px_per_um).round() as i32;
        if r > 3 {
            canvas.circle(cx, cy, r, color);
        }
    }
    // Status box (numbers via /api/vision/nozzle-center — no text drawn).
    canvas.fill_rect(10, 10, 380, 58, (30, 20, 15));
    canvas.rect(10, 10, 380, 58, (100, 70, 50));
    // Tip marker: green circle at the detected tip position (upscaled crop coords).
    if let Some(off) = offset.filter(|o| o.detected) {
        let scale = f64::from(BOTTOM_PREVIEW_W) / f64::from(CALIB_CROP_W);
        let tx = (f64::from(cx) + off.dx_um / MICRONS_PER_PIXEL * scale).round() as i32;
        let ty = (f64::from(cy) + off.dy_um / MICRONS_PER_PIXEL * scale).round() as i32;
        let tr = (off.radius_um / MICRONS_PER_PIXEL * scale).round() as i32;
        canvas.circle(tx, ty, tr.max(3), (0, 255, 0));
    }
    encode_jpeg_rgb(&rgb, BOTTOM_PREVIEW_W as u16, BOTTOM_PREVIEW_H as u16, 85)
}

/// Dark placeholder JPEG for offline streams (640×480, border box).
fn placeholder_jpeg() -> Vec<u8> {
    let (w, h) = (640u32, 480u32);
    let mut rgb = vec![40u8; (w * h * 3) as usize];
    let mut canvas = Canvas { rgb: &mut rgb, w, h };
    canvas.rect(8, 8, w as i32 - 8, h as i32 - 8, (120, 120, 120));
    encode_jpeg_rgb(&rgb, 640, 480, 70).unwrap_or_default()
}

// ---------------------------------------------------------------------------
// Capture loops (blocking threads; each camera reconnects on failure)
// ---------------------------------------------------------------------------

/// Open one camera by role (serial only, never enumeration index).
fn open_camera(id: CameraId) -> Result<MvsCamera, String> {
    match id {
        CameraId::TopMark => MvsCamera::open_top(),
        CameraId::BottomComponent => MvsCamera::open_bottom(),
    }
    .map_err(|e| e.to_string())
}

/// One camera's capture loop: open → grab → render → publish, forever (or until
/// `stop` is set). Reopens after any failure, mirroring the Python worker.
fn capture_loop(id: CameraId, state: Arc<RwLock<SharedState>>, stop: Arc<AtomicBool>) {
    while !stop.load(Ordering::Relaxed) {
        let mut camera = match open_camera(id) {
            Ok(c) => c,
            Err(e) => {
                eprintln!("camera-service: {id:?} open failed: {e} (retry in 2s)");
                sleep_blocking(Duration::from_secs(2), &stop);
                continue;
            }
        };
        eprintln!("camera-service: {id:?} opened (serial {})", camera.serial());
        {
            let mut st = write_state(&state);
            let slot = slot_mut(&mut st, id);
            slot.online = true;
        }
        let mut frames: u32 = 0;
        let mut fps_window_start = Instant::now();
        let origin = Instant::now();
        loop {
            if stop.load(Ordering::Relaxed) {
                return;
            }
            let now = TimePoint::from_nanos(
                u64::try_from(origin.elapsed().as_nanos()).unwrap_or(u64::MAX),
            );
            match camera.grab_fresh_frame(1, now) {
                Ok(frame) => {
                    frames += 1;
                    let raw_frame = Arc::new(frame);
                    let (preview, calib, offset) = render_frame(id, &raw_frame);
                    let mut st = write_state(&state);
                    let slot = slot_mut(&mut st, id);
                    slot.raw = Some((Arc::clone(&raw_frame), Instant::now()));
                    if let Some(jpeg) = preview {
                        slot.frame = Some(Arc::new(jpeg));
                    }
                    if let Some(jpeg) = calib {
                        slot.calib_frame = Some(Arc::new(jpeg));
                    }
                    if let Some(off) = offset {
                        slot.offset = off;
                    }
                    if fps_window_start.elapsed() >= Duration::from_secs(1) {
                        slot.fps = frames;
                        frames = 0;
                        fps_window_start = Instant::now();
                    }
                }
                Err(e) => {
                    eprintln!("camera-service: {id:?} grab failed: {e:?} (reopening)");
                    let mut st = write_state(&state);
                    slot_mut(&mut st, id).online = false;
                    break;
                }
            }
        }
        sleep_blocking(Duration::from_secs(1), &stop);
    }
}

/// Blocking sleep that wakes early when `stop` is set.
fn sleep_blocking(d: Duration, stop: &AtomicBool) {
    let deadline = Instant::now() + d;
    while Instant::now() < deadline {
        if stop.load(Ordering::Relaxed) {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

/// Render one grabbed frame into its JPEG(s). Errors are logged by the caller and
/// the frame is skipped (a failed render must not kill the capture loop).
fn render_frame(
    id: CameraId,
    frame: &GrayFrame,
) -> (Option<Vec<u8>>, Option<Vec<u8>>, Option<NozzleOffset>) {
    match id {
        CameraId::TopMark => match render_top(frame) {
            Ok(jpeg) => (Some(jpeg), None, None),
            Err(e) => {
                eprintln!("camera-service: top render failed: {e}");
                (None, None, None)
            }
        },
        CameraId::BottomComponent => {
            let offset = detect_nozzle_tip(frame);
            let preview = match render_bottom(frame) {
                Ok(jpeg) => Some(jpeg),
                Err(e) => {
                    eprintln!("camera-service: bottom render failed: {e}");
                    None
                }
            };
            let calib = match render_calib(frame, offset) {
                Ok(jpeg) => Some(jpeg),
                Err(e) => {
                    eprintln!("camera-service: calib render failed: {e}");
                    None
                }
            };
            (preview, calib, offset)
        }
    }
}

fn slot_mut(state: &mut SharedState, id: CameraId) -> &mut CameraSlot {
    match id {
        CameraId::TopMark => &mut state.top,
        CameraId::BottomComponent => &mut state.bottom,
    }
}

fn slot(state: &SharedState, id: CameraId) -> &CameraSlot {
    match id {
        CameraId::TopMark => &state.top,
        CameraId::BottomComponent => &state.bottom,
    }
}

/// Latest raw frame for `id`, if one arrived within `max_age`. Admin handlers
/// act on pixels, so a stale or absent frame refuses instead of measuring on
/// minutes-old light.
fn fresh_frame(
    state: &RwLock<SharedState>,
    id: CameraId,
    max_age: Duration,
) -> Option<Arc<GrayFrame>> {
    let st = read_state(state);
    match &slot(&st, id).raw {
        Some((frame, at)) if at.elapsed() <= max_age => Some(Arc::clone(frame)),
        _ => None,
    }
}

// ---------------------------------------------------------------------------
// HTTP server (hand-rolled; the service has no web framework dependency)
// ---------------------------------------------------------------------------

/// Read one complete HTTP request: headers, then exactly `Content-Length`
/// body bytes (0 for GET). Bodies are capped at [`MAX_REQUEST_BODY_BYTES`];
/// anything larger is refused before it is read in full.
async fn read_http_request(stream: &mut TcpStream) -> io::Result<(Vec<u8>, Vec<u8>)> {
    let mut buf: Vec<u8> = Vec::with_capacity(8192);
    let mut scratch = [0u8; 8192];
    loop {
        if let Some(pos) = find_subslice(&buf, b"\r\n\r\n") {
            let head_end = pos + 4;
            let content_length = parse_content_length(buf.get(..head_end).unwrap_or(&[]));
            if content_length > MAX_REQUEST_BODY_BYTES {
                return Err(io::Error::new(io::ErrorKind::InvalidData, "body too large"));
            }
            if buf.len() >= head_end + content_length {
                let mut body = buf.split_off(head_end);
                body.truncate(content_length);
                return Ok((buf, body));
            }
        }
        if buf.len() >= MAX_REQUEST_BYTES {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "request too large"));
        }
        let n = stream.read(&mut scratch).await?;
        if n == 0 {
            return Err(io::Error::new(io::ErrorKind::UnexpectedEof, "connection closed"));
        }
        buf.extend_from_slice(scratch.get(..n).unwrap_or(&[]));
    }
}

/// First offset of `needle` in `haystack`, if any.
fn find_subslice(haystack: &[u8], needle: &[u8]) -> Option<usize> {
    haystack.windows(needle.len()).position(|w| w == needle)
}

/// `Content-Length` from a header block (0 when absent or unparsable — GETs).
fn parse_content_length(head: &[u8]) -> usize {
    let text = String::from_utf8_lossy(head);
    for line in text.lines().skip(1) {
        let lower = line.to_ascii_lowercase();
        if let Some(rest) = lower.strip_prefix("content-length:") {
            if let Ok(n) = rest.trim().parse::<usize>() {
                return n;
            }
        }
    }
    0
}

/// Handle one connection: parse the request line, route, write the response.
async fn handle_conn(
    mut stream: TcpStream,
    state: Arc<RwLock<SharedState>>,
    router: Arc<MachineRouter>,
    admin: Arc<AdminState>,
    stop: Arc<AtomicBool>,
) {
    let (head, body) = match read_http_request(&mut stream).await {
        Ok(r) => r,
        Err(_) => {
            let _ =
                write_response(&mut stream, 413, "text/plain", b"Request Too Large", true).await;
            return;
        }
    };
    let head_str = String::from_utf8_lossy(&head);
    let mut lines = head_str.lines();
    let Some(first) = lines.next() else { return };
    let mut parts = first.split_whitespace();
    let method = parts.next().unwrap_or("");
    let target = parts.next().unwrap_or("/");
    let (path, query) = match target.split_once('?') {
        Some((p, q)) => (p, Some(q)),
        None => (target, None),
    };
    if method == "POST" && path.starts_with("/api/admin/") {
        handle_admin(&mut stream, &state, &admin, path, &body).await;
        return;
    }
    // SMT Studio calibration tab (`/api/calibration/*`, proxied by the console
    // on :8080 so the old pages stay same-origin).
    if (method == "POST" || method == "GET") && path.starts_with("/api/calibration/") {
        handle_calibration(&mut stream, &admin, method, path, &body).await;
        return;
    }
    // Tenengrad autofocus (`/api/camera/{top|bottom}/autofocus`).
    if method == "POST" && path.starts_with("/api/camera/") && path.ends_with("/autofocus") {
        handle_autofocus(&mut stream, &state, &admin, path, &body).await;
        return;
    }
    if method != "GET" {
        let _ = write_response(&mut stream, 405, "text/plain", b"Method Not Allowed", true).await;
        return;
    }
    match path {
        "/health" => {
            let body = b"OK";
            let _ = write_response(&mut stream, 200, "text/plain", body, true).await;
        }
        "/admin" => {
            // Single-file industrial panel, compiled into the binary so the host
            // needs no runtime file path for it.
            let html = include_str!("../webui/admin-teach.html");
            let _ =
                write_response(&mut stream, 200, "text/html; charset=utf-8", html.as_bytes(), true)
                    .await;
        }
        "/status" => {
            let body = status_json(&state);
            let _ =
                write_response(&mut stream, 200, "application/json", body.as_bytes(), true).await;
        }
        "/api/camera/light" => {
            let params = parse_query(query.unwrap_or(""));
            let cam = params.get("cam").map(String::as_str).unwrap_or("");
            let on = params.get("state").map(String::as_str).unwrap_or("") == "1";
            let targets: Vec<CameraId> = match cam {
                "upper" => vec![CameraId::TopMark],
                "lower" => vec![CameraId::BottomComponent],
                "both" => vec![CameraId::TopMark, CameraId::BottomComponent],
                _ => vec![],
            };
            if targets.is_empty() {
                let body = serde_json::json!({"error": "cam must be upper|lower|both"});
                let _ = write_response(
                    &mut stream,
                    400,
                    "application/json",
                    body.to_string().as_bytes(),
                    true,
                )
                .await;
                return;
            }
            for id in &targets {
                if let Err(e) = router.set_camera_led(*id == CameraId::TopMark, on) {
                    let body = serde_json::json!({"error": format!("LED control failed: {e:?}")});
                    let _ = write_response(
                        &mut stream,
                        502,
                        "application/json",
                        body.to_string().as_bytes(),
                        true,
                    )
                    .await;
                    return;
                }
                let mut st = write_state(&state);
                slot_mut(&mut st, *id).light = on;
            }
            let body = serde_json::json!({"cam": cam, "state": if on { 1 } else { 0 }});
            let _ = write_response(
                &mut stream,
                200,
                "application/json",
                body.to_string().as_bytes(),
                true,
            )
            .await;
        }
        "/api/vision/nozzle-center" => {
            let off = {
                let st = read_state(&state);
                st.bottom.offset
            };
            let body = serde_json::json!({
                "detected": off.detected,
                "dx_um": off.dx_um,
                "dy_um": off.dy_um,
                "radius_um": off.radius_um,
                "aligned_0201": off.detected && off.dx_um.abs() <= TIP_ALIGNED_UM && off.dy_um.abs() <= TIP_ALIGNED_UM,
                "microns_per_pixel": MICRONS_PER_PIXEL,
            });
            let _ = write_response(
                &mut stream,
                200,
                "application/json",
                body.to_string().as_bytes(),
                true,
            )
            .await;
        }
        "/snapshot/top" | "/snapshot/bottom" => {
            let id =
                if path == "/snapshot/top" { CameraId::TopMark } else { CameraId::BottomComponent };
            let frame = {
                let st = read_state(&state);
                slot(&st, id).frame.clone()
            };
            match frame {
                Some(jpeg) => {
                    let _ = write_response(&mut stream, 200, "image/jpeg", &jpeg, true).await;
                }
                None => {
                    let _ = write_response(&mut stream, 503, "text/plain", b"camera offline", true)
                        .await;
                }
            }
        }
        "/stream/top" | "/stream/bottom" | "/stream/calib" => {
            let id =
                if path == "/stream/top" { CameraId::TopMark } else { CameraId::BottomComponent };
            let calib = path == "/stream/calib";
            let _ = serve_mjpeg(&mut stream, &state, id, calib, &stop).await;
        }
        _ => {
            let _ = write_response(&mut stream, 404, "text/plain", b"Not Found", true).await;
        }
    }
}

/// Route one `POST /api/admin/*` request. Admin handlers block on UDP and
/// sleeps, so they run on a blocking thread; fresh camera frames are
/// snapshotted (cheap `Arc` clones) on the async side first.
async fn handle_admin(
    stream: &mut TcpStream,
    state: &Arc<RwLock<SharedState>>,
    admin: &Arc<AdminState>,
    path: &str,
    body: &[u8],
) {
    let admin = Arc::clone(admin);
    let path = path.to_owned();
    let body = body.to_vec();
    let top_frame = fresh_frame(state, CameraId::TopMark, ADMIN_FRAME_MAX_AGE);
    let bottom_frame = fresh_frame(state, CameraId::BottomComponent, ADMIN_FRAME_MAX_AGE);
    let result = tokio::task::spawn_blocking(move || {
        dispatch_admin(&admin, &path, &body, top_frame.as_deref(), bottom_frame.as_deref())
    })
    .await;
    match result {
        Ok(Ok(json)) => {
            let _ =
                write_response(stream, 200, "application/json", json.to_string().as_bytes(), true)
                    .await;
        }
        Ok(Err(e)) => {
            let body = serde_json::json!({"error": e});
            let _ =
                write_response(stream, 400, "application/json", body.to_string().as_bytes(), true)
                    .await;
        }
        Err(e) => {
            let body = serde_json::json!({"error": format!("admin handler task failed: {e}")});
            let _ =
                write_response(stream, 500, "application/json", body.to_string().as_bytes(), true)
                    .await;
        }
    }
}

/// `PixelCamera` over the capture loop's latest raw frame.
///
/// The sweep (`run_autofocus`) needs a camera it can grab from; the service's
/// cameras are owned by the capture loops, so this adapter reads the shared
/// slot instead of opening a second driver. A grab waits for a frame newer than
/// the last one returned (up to `grab_timeout`), discarding `discard_stale`
/// fresh arrivals first — the same freshness contract the admin handlers use
/// (`ADMIN_FRAME_MAX_AGE`), applied per grab rather than per request.
///
/// Exposure and gain are owned by the capture loop, not by a sweep: setting
/// them here is refused honestly instead of silently ignored.
struct LiveCamera {
    state: Arc<RwLock<SharedState>>,
    id: CameraId,
    /// Arrival of the last frame returned (a frame is "new" when it arrived later).
    last_seen: Option<Instant>,
    /// How long one grab waits for a new frame.
    grab_timeout: Duration,
}

impl PixelCamera for LiveCamera {
    fn id(&self) -> CameraId {
        self.id
    }

    fn set_exposure_us(&mut self, _exposure_us: f64) -> Result<(), CameraError> {
        Err(CameraError::Sdk(
            "exposure is owned by the capture loop; a sweep cannot change it".to_owned(),
        ))
    }

    fn set_gain_db(&mut self, _gain_db: f64) -> Result<(), CameraError> {
        Err(CameraError::Sdk(
            "gain is owned by the capture loop; a sweep cannot change it".to_owned(),
        ))
    }

    fn grab_fresh_frame(
        &mut self,
        discard_stale: usize,
        _now: TimePoint,
    ) -> Result<GrayFrame, CameraError> {
        let deadline = Instant::now() + self.grab_timeout;
        let mut fresh_seen = 0usize;
        loop {
            let current = {
                let st = read_state(&self.state);
                slot(&st, self.id).raw.clone()
            };
            if let Some((frame, at)) = current {
                if at.elapsed() <= ADMIN_FRAME_MAX_AGE && Some(at) != self.last_seen {
                    self.last_seen = Some(at);
                    fresh_seen += 1;
                    if fresh_seen > discard_stale {
                        return Ok((*frame).clone());
                    }
                }
            }
            if Instant::now() >= deadline {
                return Err(CameraError::Timeout);
            }
            std::thread::sleep(Duration::from_millis(20));
        }
    }
}

async fn handle_calibration(
    stream: &mut TcpStream,
    admin: &Arc<AdminState>,
    method: &str,
    path: &str,
    body: &[u8],
) {
    let admin = Arc::clone(admin);
    let method = method.to_owned();
    let path = path.to_owned();
    let body = body.to_vec();
    let result =
        tokio::task::spawn_blocking(move || dispatch_calibration(&admin, &method, &path, &body))
            .await;
    match result {
        Ok(Ok(json)) => {
            let _ =
                write_response(stream, 200, "application/json", json.to_string().as_bytes(), true)
                    .await;
        }
        Ok(Err(e)) => {
            let body = serde_json::json!({"error": e});
            let _ =
                write_response(stream, 400, "application/json", body.to_string().as_bytes(), true)
                    .await;
        }
        Err(e) => {
            let body =
                serde_json::json!({"error": format!("calibration handler task failed: {e}")});
            let _ =
                write_response(stream, 500, "application/json", body.to_string().as_bytes(), true)
                    .await;
        }
    }
}

/// Synchronous Studio-calibration dispatcher: path → DTO → [`AdminState`]
/// handler → JSON. Every arm returns `Ok(json)` on success (HTTP 200) or
/// `Err(message)` on refusal (HTTP 400); the response field names are exactly
/// what `webui/index.html` reads.
fn dispatch_calibration(
    admin: &AdminState,
    method: &str,
    path: &str,
    body: &[u8],
) -> Result<serde_json::Value, String> {
    let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    match (method, segs.as_slice()) {
        ("GET", ["api", "calibration", "get"]) => admin.calibration_matrix(),
        ("POST", ["api", "calibration", "save"]) => {
            let req: CalibrationSaveReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            admin.save_calibration_focus(&req)
        }
        ("POST", ["api", "calibration", "move-to-bottom-cam"]) => {
            let req: MoveToBottomCamReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            admin.move_nozzle_to_bottom_cam(&req)
        }
        ("POST", ["api", "calibration", "set-cam-center"]) => {
            let req: SetCamCenterReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            admin.set_bottom_cam_center(&req)
        }
        _ => Err(format!("unknown calibration route: {method} {path}")),
    }
}

async fn handle_autofocus(
    stream: &mut TcpStream,
    state: &Arc<RwLock<SharedState>>,
    admin: &Arc<AdminState>,
    path: &str,
    body: &[u8],
) {
    let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    let cam = match segs.as_slice() {
        ["api", "camera", cam, "autofocus"] => match *cam {
            "top" => CameraId::TopMark,
            "bottom" => CameraId::BottomComponent,
            _ => {
                let body = serde_json::json!({"error": format!("unknown camera {cam:?} (expected top|bottom)")});
                let _ = write_response(
                    stream,
                    400,
                    "application/json",
                    body.to_string().as_bytes(),
                    true,
                )
                .await;
                return;
            }
        },
        _ => {
            let body = serde_json::json!({"error": format!("unknown autofocus route: {path}")});
            let _ =
                write_response(stream, 400, "application/json", body.to_string().as_bytes(), true)
                    .await;
            return;
        }
    };
    let req: AutofocusReq = match serde_json::from_slice(body) {
        Ok(r) => r,
        Err(e) => {
            let body = serde_json::json!({"error": format!("bad JSON: {e}")});
            let _ =
                write_response(stream, 400, "application/json", body.to_string().as_bytes(), true)
                    .await;
            return;
        }
    };
    let admin = Arc::clone(admin);
    let state = Arc::clone(state);
    // The sweep blocks for minutes (Z settle waits + frame grabs), so it runs
    // on a blocking thread like the other motion handlers.
    let result = tokio::task::spawn_blocking(move || {
        let mut live =
            LiveCamera { state, id: cam, last_seen: None, grab_timeout: Duration::from_secs(5) };
        admin.run_autofocus_sweep(&mut live, cam, &req)
    })
    .await;
    match result {
        Ok(Ok(json)) => {
            let _ =
                write_response(stream, 200, "application/json", json.to_string().as_bytes(), true)
                    .await;
        }
        Ok(Err(e)) => {
            let body = serde_json::json!({"error": e});
            let _ =
                write_response(stream, 400, "application/json", body.to_string().as_bytes(), true)
                    .await;
        }
        Err(e) => {
            let body = serde_json::json!({"error": format!("autofocus handler task failed: {e}")});
            let _ =
                write_response(stream, 500, "application/json", body.to_string().as_bytes(), true)
                    .await;
        }
    }
}

/// Synchronous admin dispatcher: path → DTO → [`AdminState`] handler → JSON.
/// Every arm returns `Ok(json)` on success (HTTP 200) or `Err(message)` on
/// refusal (HTTP 400); the response field names are exactly what
/// `webui/admin-teach.html` reads.
fn dispatch_admin(
    admin: &AdminState,
    path: &str,
    body: &[u8],
    top_frame: Option<&GrayFrame>,
    bottom_frame: Option<&GrayFrame>,
) -> Result<serde_json::Value, String> {
    let segs: Vec<&str> = path.split('/').filter(|s| !s.is_empty()).collect();
    match segs.as_slice() {
        ["api", "admin", "session", "arm"] => {
            let req: ArmSessionReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            admin.arm_session(&req)?;
            Ok(serde_json::json!({"ok": true}))
        }
        ["api", "admin", "session", "disarm"] => {
            admin.disarm_session();
            Ok(serde_json::json!({"ok": true}))
        }
        ["api", "admin", "stop-all"] => {
            let resp = admin.stop_all();
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }
        ["api", "admin", "jog"] => {
            let req: JogReq = serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let (x, y) = admin.handle_jog(&req)?;
            Ok(serde_json::json!({"gantry_xy_mm": [x, y]}))
        }
        ["api", "admin", "click-center"] => {
            let req: ClickCenterReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let (x, y) = admin.handle_click_center(&req)?;
            Ok(serde_json::json!({"gantry_xy_mm": [x, y]}))
        }
        ["api", "admin", "nozzle", head, "stamp-calibrate"] => {
            let head_id: u8 = head.parse().map_err(|_| format!("bad head id: {head}"))?;
            let req: StampCalibrateReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            if req.head_id != head_id {
                return Err("head_id in path and body differ".to_owned());
            }
            let off = admin.handle_stamp_calibrate(&req, top_frame)?;
            serde_json::to_value(off).map_err(|e| e.to_string())
        }
        ["api", "admin", "feeder", slot, "dry-hover"] => {
            let slot: u8 = slot.parse().map_err(|_| format!("bad feeder slot: {slot}"))?;
            let req: DryHoverReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let resp = admin.handle_dry_hover(slot, &req)?;
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }
        ["api", "admin", "feeder", slot, "verify-pick"] => {
            let slot: u8 = slot.parse().map_err(|_| format!("bad feeder slot: {slot}"))?;
            let req: VerifyPickReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let resp = admin.handle_verify_pick(slot, &req, bottom_frame)?;
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }
        ["api", "admin", "feeder", slot, "nudge"] => {
            let slot: u8 = slot.parse().map_err(|_| format!("bad feeder slot: {slot}"))?;
            let req: FeederNudgeReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let (x, y) = admin.handle_feeder_nudge(slot, &req)?;
            Ok(serde_json::json!({"pick_xy_mm": [x, y]}))
        }
        ["api", "admin", "part", "release"] => {
            let req: PartReleaseReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let resp = admin.handle_part_release(&req)?;
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }
        ["api", "admin", "board", "fiducials", "align"] => {
            let req: BoardFiducialAlignReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let (aln, max_res_um) = admin.handle_board_fiducial_align(&req)?;
            Ok(serde_json::json!({
                "rotation_deg": aln.rotation_correction_deg(),
                "max_residual_um": max_res_um,
            }))
        }
        ["api", "admin", "place", "verify-pad"] => {
            let req: VerifyPadReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let resp = admin.handle_verify_pad(&req)?;
            serde_json::to_value(resp).map_err(|e| e.to_string())
        }
        ["api", "admin", "place", "settings"] => {
            let settings: PlacementSettings =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            admin.handle_save_placement_settings(settings)?;
            Ok(serde_json::json!({"ok": true}))
        }
        ["api", "admin", "camera", cam, "nine-point"] => {
            let req: NinePointSaveReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let saved = admin.handle_save_nine_point(cam, &req)?;
            serde_json::to_value(saved).map_err(|e| e.to_string())
        }
        ["api", "admin", "place", "trial-place"] => {
            let req: TrialPlaceReq =
                serde_json::from_slice(body).map_err(|e| format!("bad JSON: {e}"))?;
            let (x, y, a) = admin.handle_trial_place(&req, bottom_frame)?;
            Ok(serde_json::json!({"pad_xy_mm": [x, y], "target_angle_deg": a}))
        }
        _ => Err(format!("unknown admin route: {path}")),
    }
}

/// Parse a `a=b&c=d` query string (no percent-decoding needed for our parameters).
fn parse_query(query: &str) -> HashMap<String, String> {
    let mut out = HashMap::new();
    for pair in query.split('&') {
        if let Some((k, v)) = pair.split_once('=') {
            out.insert(k.to_string(), v.to_string());
        }
    }
    out
}

/// Write one complete HTTP response (`Connection: close`).
async fn write_response(
    stream: &mut TcpStream,
    code: u16,
    content_type: &str,
    body: &[u8],
    close: bool,
) -> io::Result<()> {
    let reason = match code {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        413 => "Request Too Large",
        500 => "Internal Server Error",
        502 => "Bad Gateway",
        503 => "Service Unavailable",
        _ => "OK",
    };
    // The header block MUST end with the blank line (`\r\n\r\n`): without it the
    // body bytes are parsed as more headers by every HTTP client — curl
    // reports "transfer closed with N bytes remaining", Python raises
    // `IncompleteRead`, and .NET fails with "Header name is invalid" — even
    // though every byte was written and `Content-Length` was exact. (This was
    // the host smoke-test failure of 2026-12-01: the missing terminator, not a
    // missing flush or a wrong length.)
    let header = format!(
        "HTTP/1.1 {code} {reason}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n{}\r\n\r\n",
        body.len(),
        if close { "Connection: close" } else { "Connection: keep-alive" }
    );
    stream.write_all(header.as_bytes()).await?;
    stream.write_all(body).await?;
    stream.flush().await
}

/// `/status` JSON, mirroring the prototype's fields.
fn status_json(state: &RwLock<SharedState>) -> String {
    let st = read_state(state);
    serde_json::json!({
        "cameras": {
            "top": {
                "model": "MV-CB060-10GM-S-W",
                "serial": "DA6699970",
                "online": st.top.online,
                "fps": st.top.fps,
                "light": st.top.light,
            },
            "bottom": {
                "model": "MV-CU013-A0UM",
                "serial": "DA5607758",
                "online": st.bottom.online,
                "fps": st.bottom.fps,
                "light": st.bottom.light,
            },
        },
        "nozzle_center": {
            "detected": st.bottom.offset.detected,
            "dx_um": st.bottom.offset.dx_um,
            "dy_um": st.bottom.offset.dy_um,
            "radius_um": st.bottom.offset.radius_um,
        },
    })
    .to_string()
}

/// Serve one MJPEG stream until the client disconnects or the service stops.
async fn serve_mjpeg(
    stream: &mut TcpStream,
    state: &RwLock<SharedState>,
    id: CameraId,
    calib: bool,
    stop: &AtomicBool,
) -> io::Result<()> {
    let header = "HTTP/1.1 200 OK\r\nContent-Type: multipart/x-mixed-replace; boundary=frame\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
    stream.write_all(header.as_bytes()).await?;
    let placeholder = placeholder_jpeg();
    let mut ticker = tokio::time::interval(Duration::from_millis(40));
    loop {
        ticker.tick().await;
        if stop.load(Ordering::Relaxed) {
            return Ok(());
        }
        let frame: Option<Arc<Vec<u8>>> = {
            let st = read_state(state);
            let slot = slot(&st, id);
            if calib {
                slot.calib_frame.clone().or_else(|| slot.frame.clone())
            } else {
                slot.frame.clone()
            }
        };
        let jpeg: &[u8] = frame.as_deref().unwrap_or(&placeholder);
        let part_header = format!(
            "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
            jpeg.len()
        );
        if stream.write_all(part_header.as_bytes()).await.is_err() {
            return Ok(());
        }
        if stream.write_all(jpeg).await.is_err() {
            return Ok(());
        }
        if stream.write_all(b"\r\n").await.is_err() {
            return Ok(());
        }
        if stream.flush().await.is_err() {
            return Ok(());
        }
    }
}

// ---------------------------------------------------------------------------
// Entry point
// ---------------------------------------------------------------------------

/// Run the camera service until Ctrl-C. Builds the fitted three-controller
/// topology router with the real ZMC driver, then serves HTTP on `config.port`.
pub fn run(config: CameraServiceConfig) -> Result<(), String> {
    let rt = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("failed to build tokio runtime: {e}"))?;
    rt.block_on(serve(config))
}

/// Build the Admin Teach state from the store + router. The feeder bank and
/// the v3 admin tables live in one SQLite store (`config.store`, default
/// `calibration.db`): [`BankStore::open`] runs the v1 → v3 migration, and the
/// second connection re-runs v3 idempotently. Nine-point affine fits load
/// from the `camera_affine_calibration` table here (validated rows only);
/// a fresh store still starts unset — `nine_point` must run first.
fn build_admin_state(
    config: &CameraServiceConfig,
    router: Arc<MachineRouter>,
) -> Result<Arc<AdminState>, String> {
    let bank_store = BankStore::open(&config.store)
        .map_err(|e| format!("calibration store open failed: {e}"))?;
    let bank = bank_store.load_bank().map_err(|e| format!("feeder bank load failed: {e}"))?;
    let mut db =
        Connection::open(&config.store).map_err(|e| format!("admin store open failed: {e}"))?;
    db.busy_timeout(Duration::from_secs(5))
        .map_err(|e| format!("admin store busy_timeout failed: {e}"))?;
    migrate_to_v3(&mut db).map_err(|e| format!("admin store v3 migration failed: {e}"))?;
    let gantry_xy_mm = match router.gantry_position_mm() {
        Ok(xy) => xy,
        Err(e) => {
            eprintln!("camera-service: gantry position unknown ({e:?}); starting at (0, 0)");
            (0.0, 0.0)
        }
    };
    // The nine-point fits persist in SQLite: a restart must not lose the
    // calibration, or the on-host procedure dead-ends at step 5. Validated
    // rows only — an unvalidated row loads as absent and the service refuses
    // honestly until a validated fit is saved.
    let top_affine = load_validated_affine(&db, "top")?.map(|c| (c.fit, c.optical_center_px));
    let bottom_affine = load_validated_affine(&db, "bottom")?.map(|c| (c.fit, c.optical_center_px));
    Ok(Arc::new(AdminState {
        router,
        cancel: CancelToken::new(),
        feeders: Mutex::new(bank),
        bank_store: Mutex::new(bank_store),
        db: Mutex::new(db),
        session: Mutex::new(None),
        top_affine: Mutex::new(top_affine),
        bottom_affine: Mutex::new(bottom_affine),
        gantry_xy_mm: Mutex::new(gantry_xy_mm),
        z_retracted: Mutex::new(false),
        active_board_alignment: Mutex::new(None),
        xy_limits_mm: config.xy_limits_mm,
        bottom_cam_center_xy_mm: Mutex::new(config.bottom_cam_center_xy_mm),
        max_single_nudge_mm: 0.50,
    }))
}

/// Load one stored nine-point fit for service start: `Some` only when a
/// validated row exists. An unvalidated row is reported and ignored — it is
/// a record, not a calibration, and must not drive motion.
fn load_validated_affine(
    db: &Connection,
    camera: &str,
) -> Result<Option<CameraAffineCalibration>, String> {
    match load_camera_affine_calibration(db, camera)
        .map_err(|e| format!("nine-point load failed: {e}"))?
    {
        Some(c) if c.validated => Ok(Some(c)),
        Some(c) => {
            eprintln!(
                "camera-service: stored {camera} nine-point fit is unvalidated (max residual {:.3} mm) — ignoring until a validated fit is saved",
                c.max_residual_mm
            );
            Ok(None)
        }
        None => Ok(None),
    }
}

async fn serve(config: CameraServiceConfig) -> Result<(), String> {
    // The router owns the LED path: gantry UDP for the lower LED, head UDP for the
    // upper LED, ZMC303X as the motion backend of the fitted topology. Opening the
    // ZMC driver verifies the controller is reachable before any LED is switched.
    // The console (port 8080) binds the same telemetry port: whichever process
    // starts second falls back to loopback :6667 and reads the forwarded copies
    // (`smt_link::udp::STATUS_PORT_FALLBACK`). The :6666 owner forwards every
    // datagram it receives, so both processes see the boards.
    let link = MachineLink::connect_or_fallback(config.gantry_ip, config.head_ip).map_err(|e| {
        format!("MachineLink connect failed ({:?}/{:?}): {e}", config.gantry_ip, config.head_ip)
    })?;
    eprintln!(
        "telemetry port: {}",
        if link.owns_status_port() {
            ":6666 (owner — forwarding copies to 127.0.0.1:6667)"
        } else {
            "127.0.0.1:6667 (fallback — reading forwarded copies)"
        }
    );
    let zmc = ZmcDriver::open(ZmcConfig { ip: config.zmc_ip, ..Default::default() })
        .map_err(|e| format!("ZMC303X open failed: {e}"))?;
    let router = Arc::new(
        MachineRouter::new(
            MachineTopology::ThreeControllerZmc303x,
            Arc::new(link),
            Some(Arc::new(zmc)),
        )
        .map_err(|e| format!("topology router failed: {e:?}"))?,
    );
    let admin = build_admin_state(&config, Arc::clone(&router))?;
    let state = Arc::new(RwLock::new(SharedState::default()));
    let stop = Arc::new(AtomicBool::new(false));

    for id in [CameraId::TopMark, CameraId::BottomComponent] {
        let state = Arc::clone(&state);
        let stop = Arc::clone(&stop);
        tokio::task::spawn_blocking(move || capture_loop(id, state, stop));
    }

    let listener = TcpListener::bind((config.bind, config.port))
        .await
        .map_err(|e| format!("failed to bind {}:{}: {e}", config.bind, config.port))?;
    eprintln!("camera-service: listening on {}:{}", config.bind, config.port);

    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => {
                eprintln!("camera-service: Ctrl-C, shutting down");
                stop.store(true, Ordering::Relaxed);
                return Ok(());
            }
            accepted = listener.accept() => {
                match accepted {
                    Ok((stream, _)) => {
                        let state = Arc::clone(&state);
                        let router = Arc::clone(&router);
                        let admin = Arc::clone(&admin);
                        let stop = Arc::clone(&stop);
                        tokio::spawn(async move {
                            handle_conn(stream, state, router, admin, stop).await;
                        });
                    }
                    Err(e) => {
                        eprintln!("camera-service: accept failed: {e}");
                    }
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::time::TimePoint;
    use smt_vision::camera::FrameHandle;

    fn test_frame(id: CameraId, w: u32, h: u32, fill: u8) -> GrayFrame {
        GrayFrame::new(
            FrameHandle {
                camera: id,
                frame_id: 0,
                triggered_at: TimePoint::from_nanos(0),
                ready_at: TimePoint::from_nanos(0),
                width_px: w,
                height_px: h,
            },
            vec![fill; (w * h) as usize],
        )
        .expect("test frame")
    }

    fn is_jpeg(bytes: &[u8]) -> bool {
        bytes.len() > 4
            && bytes[0] == 0xFF
            && bytes[1] == 0xD8
            && bytes[bytes.len() - 2] == 0xFF
            && bytes[bytes.len() - 1] == 0xD9
    }

    #[test]
    fn downscale_keeps_uniform_frames_uniform() {
        let src = vec![200u8; 1280 * 1024];
        let out = downscale_bilinear(&src, 1280, 1024, 640, 512);
        assert_eq!(out.len(), 640 * 512);
        assert!(out.iter().all(|&v| v == 200));
    }

    #[test]
    fn downscale_averages_a_2x2_block() {
        let src = vec![0u8, 100, 200, 255];
        let out = downscale_bilinear(&src, 2, 2, 1, 1);
        assert_eq!(out.len(), 1);
        // Bilinear sample at the block centre = mean of the four corners.
        assert!((out[0] as i32 - 139).abs() <= 1, "got {}", out[0]);
    }

    #[test]
    fn downscale_identity_preserves_pixels() {
        let src: Vec<u8> = (0..16).collect();
        let out = downscale_bilinear(&src, 4, 4, 4, 4);
        assert_eq!(out, src);
    }

    #[test]
    fn default_bind_is_loopback_only() {
        // The admin API has no authentication and can move the machine once
        // armed: the default must never listen on the LAN.
        let cfg = CameraServiceConfig::default();
        assert_eq!(cfg.bind, Ipv4Addr::new(127, 0, 0, 1));
        assert_eq!(cfg.bind, DEFAULT_BIND);
        assert_eq!(cfg.port, DEFAULT_PORT);
    }

    #[test]
    fn mono_to_rgb_expands_grey() {
        assert_eq!(mono_to_rgb(&[0, 128, 255]), vec![0, 0, 0, 128, 128, 128, 255, 255, 255]);
    }

    #[test]
    fn center_crop_takes_the_middle() {
        // 6x4 frame with pixel = x; centre 2x2 crop starts at (2, 1).
        let mut pixels = vec![0u8; 6 * 4];
        for y in 0..4 {
            for x in 0..6 {
                pixels[y * 6 + x] = x as u8;
            }
        }
        let frame = GrayFrame::new(
            FrameHandle {
                camera: CameraId::BottomComponent,
                frame_id: 0,
                triggered_at: TimePoint::from_nanos(0),
                ready_at: TimePoint::from_nanos(0),
                width_px: 6,
                height_px: 4,
            },
            pixels,
        )
        .expect("test frame");
        assert_eq!(center_crop(&frame, 2, 2), vec![2, 3, 2, 3]);
    }

    #[test]
    fn tip_detection_measures_a_known_disc() {
        // 1280x1024 bottom frame, bright background, one dark disc (r=20) centred
        // 10 px right of the frame centre → dx = 10 * 3.75 = 37.5 µm, dy = 0.
        let (w, h) = (1280u32, 1024u32);
        let mut pixels = vec![200u8; (w * h) as usize];
        for y in 0..h {
            for x in 0..w {
                let dx = x as i32 - 650;
                let dy = y as i32 - 512;
                if dx * dx + dy * dy <= 20 * 20 {
                    pixels[(y * w + x) as usize] = 10;
                }
            }
        }
        let frame = GrayFrame::new(
            FrameHandle {
                camera: CameraId::BottomComponent,
                frame_id: 0,
                triggered_at: TimePoint::from_nanos(0),
                ready_at: TimePoint::from_nanos(0),
                width_px: w,
                height_px: h,
            },
            pixels,
        )
        .expect("test frame");
        let off = detect_nozzle_tip(&frame).expect("tip found");
        assert!(off.detected);
        assert!((off.dx_um - 37.5).abs() < 2.0, "dx_um = {}", off.dx_um);
        assert!(off.dy_um.abs() < 2.0, "dy_um = {}", off.dy_um);
        assert!((off.radius_um - 75.0).abs() < 5.0, "radius_um = {}", off.radius_um);
    }

    #[test]
    fn tip_detection_finds_nothing_on_a_blank_frame() {
        let frame = test_frame(CameraId::BottomComponent, 1280, 1024, 200);
        assert!(detect_nozzle_tip(&frame).is_none());
    }

    #[test]
    fn renders_produce_valid_jpegs() {
        let top = test_frame(CameraId::TopMark, 3072, 2048, 128);
        assert!(is_jpeg(&render_top(&top).expect("top render")));
        let bottom = test_frame(CameraId::BottomComponent, 1280, 1024, 128);
        assert!(is_jpeg(&render_bottom(&bottom).expect("bottom render")));
        assert!(is_jpeg(&render_calib(&bottom, None).expect("calib render")));
        assert!(is_jpeg(&placeholder_jpeg()));
    }

    #[test]
    fn query_parsing_splits_pairs() {
        let q = parse_query("cam=upper&state=1");
        assert_eq!(q.get("cam").map(String::as_str), Some("upper"));
        assert_eq!(q.get("state").map(String::as_str), Some("1"));
        assert!(parse_query("").is_empty());
    }

    #[test]
    fn status_json_names_both_cameras() {
        let state = RwLock::new(SharedState::default());
        let json = status_json(&state);
        assert!(json.contains("DA6699970"), "{json}");
        assert!(json.contains("DA5607758"), "{json}");
    }

    // --- HTTP response framing regression tests (2026-12-01 host failure) ---
    //
    // `write_response` used to emit the header block WITHOUT the terminating
    // blank line, so every HTTP client parsed the body bytes as more headers
    // and never saw a body (curl: "transfer closed with N bytes remaining",
    // Python: `IncompleteRead`, .NET: "Header name is invalid") — even though
    // all bytes were written and `Content-Length` was exact. These tests read
    // a whole response off a loopback socket and assert it parses as valid
    // HTTP: blank-line-terminated headers, `Content-Length` == body length,
    // body bytes exactly as sent.

    use std::sync::atomic::AtomicU64;

    static HTTP_TEST_STORE_COUNTER: AtomicU64 = AtomicU64::new(0);

    /// Split one raw HTTP response at the FIRST blank line; assert the body
    /// length equals `Content-Length`; return `(head, body)`.
    fn split_response(raw: &[u8]) -> (Vec<u8>, Vec<u8>) {
        let pos =
            find_subslice(raw, b"\r\n\r\n").expect("response header block ends with a blank line");
        let head = raw.get(..pos).unwrap_or(&[]).to_vec();
        let body = raw.get(pos + 4..).unwrap_or(&[]).to_vec();
        let cl = parse_content_length(&head);
        assert_eq!(body.len(), cl, "body length must equal Content-Length");
        (head, body)
    }

    #[tokio::test]
    async fn write_response_terminates_headers_and_delivers_full_body() {
        for size in [275usize, 200_000] {
            // Body with embedded CRLFCRLF sequences: a client that splits at
            // the FIRST blank line must still recover the whole body.
            let mut body: Vec<u8> = (0..size).map(|i| (i % 251) as u8).collect();
            for at in [10usize, 1000, size / 2] {
                if at + 4 <= size {
                    body[at..at + 4].copy_from_slice(b"\r\n\r\n");
                }
            }
            let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
            let addr = listener.local_addr().expect("addr");
            let body_for_server = body.clone();
            let server = tokio::spawn(async move {
                let (mut stream, _) = listener.accept().await.expect("accept");
                // `handle_conn` reads the whole request before responding; do
                // the same — closing with the request still unread in the
                // receive buffer resets the connection (RST) and discards the
                // response bytes the client has not read yet.
                let _ = read_http_request(&mut stream).await;
                write_response(
                    &mut stream,
                    200,
                    "application/octet-stream",
                    &body_for_server,
                    true,
                )
                .await
                .expect("write_response succeeds");
                // `handle_conn` drops the stream right after the response; do
                // the same so the client sees EOF.
            });
            let mut client = TcpStream::connect(addr).await.expect("connect");
            client.write_all(b"GET /x HTTP/1.1\r\nHost: x\r\n\r\n").await.expect("request write");
            let mut raw = Vec::new();
            client.read_to_end(&mut raw).await.expect("read_to_end");
            server.await.expect("server task");
            let (head, got) = split_response(&raw);
            assert_eq!(got, body, "body bytes must round-trip exactly (size {size})");
            assert!(
                std::str::from_utf8(&head).expect("head is ASCII").contains("Content-Length: "),
                "head: {}",
                String::from_utf8_lossy(&head)
            );
        }
    }

    /// Serialises the loopback-router tests in this binary (the `:6666` link
    /// is a single fixed port; the guard is held for the whole test because
    /// the link lives that long). An async-aware lock: the guard is held
    /// across await points, which clippy forbids for a `std` mutex guard.
    /// Cross-binary clashes are still handled by the retry loop below.
    static HTTP_LINK_LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

    /// Loopback `:6666` link for the router, retrying on `AddrInUse` like
    /// `admin_api::tests::test_state` (another test binary may hold it).
    /// Returns the router and the link guard, which the caller must keep alive
    /// for the whole test.
    async fn loopback_router() -> (Arc<MachineRouter>, tokio::sync::MutexGuard<'static, ()>) {
        let link_guard = HTTP_LINK_LOCK.lock().await;
        let mut link = None;
        for _ in 0..100 {
            match MachineLink::connect(Ipv4Addr::new(127, 0, 0, 1), Ipv4Addr::new(127, 0, 0, 1)) {
                Ok(l) => {
                    link = Some(l);
                    break;
                }
                Err(e) if e.kind() == std::io::ErrorKind::AddrInUse => {
                    tokio::time::sleep(Duration::from_millis(50)).await;
                }
                Err(e) => panic!("loopback link connects: {e}"),
            }
        }
        let link = link.expect("loopback link connects (port 6666 stayed busy)");
        (
            Arc::new(
                MachineRouter::new(MachineTopology::TwoBoardVendorGantry, Arc::new(link), None)
                    .expect("router builds"),
            ),
            link_guard,
        )
    }

    /// A throwaway [`AdminState`] on the loopback router, like
    /// `admin_api::tests::test_state`. Returns the store path for cleanup.
    fn test_admin_state(router: Arc<MachineRouter>) -> (AdminState, std::path::PathBuf) {
        let n = HTTP_TEST_STORE_COUNTER.fetch_add(1, Ordering::SeqCst);
        let store_path =
            std::env::temp_dir().join(format!("camera_http_test_{}_{n}.db", std::process::id()));
        let bank_store = BankStore::open(&store_path).expect("test store opens");
        let bank = bank_store.load_bank().expect("empty bank loads");
        let db = Connection::open_in_memory().expect("in-memory db opens");
        (
            AdminState {
                router,
                cancel: CancelToken::new(),
                feeders: Mutex::new(bank),
                bank_store: Mutex::new(bank_store),
                db: Mutex::new(db),
                session: Mutex::new(None),
                top_affine: Mutex::new(None),
                bottom_affine: Mutex::new(None),
                gantry_xy_mm: Mutex::new((0.0, 0.0)),
                z_retracted: Mutex::new(false),
                active_board_alignment: Mutex::new(None),
                xy_limits_mm: None,
                bottom_cam_center_xy_mm: Mutex::new(None),
                max_single_nudge_mm: 0.50,
            },
            store_path,
        )
    }

    fn remove_store_files(path: &std::path::Path) {
        for suffix in ["", "-wal", "-shm"] {
            let p = std::path::PathBuf::from(format!("{}{suffix}", path.display()));
            let _ = std::fs::remove_file(p);
        }
    }

    /// End-to-end: `GET /snapshot/top` through the real [`handle_conn`] must
    /// deliver a large seeded frame byte-for-byte (the host case: 13,547 bytes
    /// arrived as 13,485 with 62 missing).
    #[tokio::test]
    async fn handle_conn_snapshot_delivers_full_body() {
        let mut jpeg = vec![0xAB; 100_000];
        jpeg[0] = 0xFF;
        jpeg[1] = 0xD8;
        jpeg[100_000 - 2] = 0xFF;
        jpeg[100_000 - 1] = 0xD9;
        jpeg[5000..5004].copy_from_slice(b"\r\n\r\n");
        let state = Arc::new(RwLock::new(SharedState::default()));
        {
            let mut st = write_state(&state);
            st.top.frame = Some(Arc::new(jpeg.clone()));
        }
        let (router, _link_guard) = loopback_router().await;
        let (admin, store_path) = test_admin_state(Arc::clone(&router));
        let stop = Arc::new(AtomicBool::new(false));
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.expect("accept");
            handle_conn(stream, state, router, Arc::new(admin), stop).await;
        });
        let mut client = TcpStream::connect(addr).await.expect("connect");
        client
            .write_all(b"GET /snapshot/top HTTP/1.1\r\nHost: x\r\n\r\n")
            .await
            .expect("request write");
        let mut raw = Vec::new();
        client.read_to_end(&mut raw).await.expect("read_to_end");
        server.await.expect("server task");
        let (_head, got) = split_response(&raw);
        assert_eq!(got, jpeg, "snapshot body must round-trip exactly");
        remove_store_files(&store_path);
    }

    /// End-to-end: `GET /status` through the real [`handle_conn`] must return
    /// a body that parses as JSON (the host case: headers arrived, body never
    /// did — `Content-Length: 275` with 0 body bytes read).
    #[tokio::test]
    async fn handle_conn_status_returns_parseable_json() {
        let state = Arc::new(RwLock::new(SharedState::default()));
        let (router, _link_guard) = loopback_router().await;
        let (admin, store_path) = test_admin_state(Arc::clone(&router));
        let stop = Arc::new(AtomicBool::new(false));
        let listener = TcpListener::bind("127.0.0.1:0").await.expect("bind");
        let addr = listener.local_addr().expect("addr");
        let server = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.expect("accept");
            handle_conn(stream, state, router, Arc::new(admin), stop).await;
        });
        let mut client = TcpStream::connect(addr).await.expect("connect");
        client.write_all(b"GET /status HTTP/1.1\r\nHost: x\r\n\r\n").await.expect("request write");
        let mut raw = Vec::new();
        client.read_to_end(&mut raw).await.expect("read_to_end");
        server.await.expect("server task");
        let (_head, body) = split_response(&raw);
        let value: serde_json::Value =
            serde_json::from_slice(&body).expect("status body parses as JSON");
        assert_eq!(value["cameras"]["top"]["serial"], "DA6699970");
        remove_store_files(&store_path);
    }

    #[test]
    fn live_camera_grabs_only_new_frames() {
        let state = Arc::new(RwLock::new(SharedState::default()));
        let first = test_frame(CameraId::BottomComponent, 4, 4, 100);
        {
            let mut st = write_state(&state);
            slot_mut(&mut st, CameraId::BottomComponent).raw =
                Some((Arc::new(first.clone()), Instant::now()));
        }
        let mut live = LiveCamera {
            state: Arc::clone(&state),
            id: CameraId::BottomComponent,
            last_seen: None,
            grab_timeout: Duration::from_millis(100),
        };
        let got =
            live.grab_fresh_frame(0, TimePoint::from_nanos(0)).expect("first fresh frame grabs");
        assert_eq!(got.pixels(), first.pixels());
        // Same frame, no new arrival: the grab waits out its timeout instead of
        // returning the stale frame again.
        let err = live.grab_fresh_frame(0, TimePoint::from_nanos(0)).unwrap_err();
        assert!(matches!(err, CameraError::Timeout), "{err:?}");
        // A newer arrival is returned.
        let second = test_frame(CameraId::BottomComponent, 4, 4, 200);
        {
            let mut st = write_state(&state);
            slot_mut(&mut st, CameraId::BottomComponent).raw =
                Some((Arc::new(second.clone()), Instant::now()));
        }
        let got = live.grab_fresh_frame(0, TimePoint::from_nanos(0)).expect("newer frame grabs");
        assert_eq!(got.pixels(), second.pixels());
    }

    #[tokio::test]
    async fn calibration_routes_dispatch_to_the_admin_state() {
        // The dispatcher is exercised through the admin state in admin_api's
        // tests; here only the route table is pinned: unknown routes refuse,
        // and GET on a POST-only route refuses.
        let (router, _link_guard) = loopback_router().await;
        let (admin, store_path) = test_admin_state(Arc::clone(&router));
        assert!(dispatch_calibration(&admin, "GET", "/api/calibration/nope", b"").is_err());
        assert!(dispatch_calibration(&admin, "GET", "/api/calibration/save", b"{}").is_err());
        remove_store_files(&store_path);
    }
}
