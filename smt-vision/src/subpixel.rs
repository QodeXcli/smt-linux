//! Pure-Rust sub-pixel vision alignment for PCB fiducials (TopMark) and SMD components
//! (BottomComponent), outputting [`crate::matcher::Detection`] with genuine residual
//! `sigma_px` (never an invented zero) so it plugs directly into [`crate::pipeline::align`].

use crate::frame::{GrayFrame, Roi};
use crate::matcher::{Detection, MatchOutcome};

/// Sub-pixel edge search along a ray using bilinear interpolation and 3-point parabolic
/// peak fitting on the central gradient.
#[must_use]
fn find_subpixel_edge_on_ray(
    frame: &GrayFrame,
    origin: (f64, f64),
    dir: (f64, f64),
    half_len_px: i32,
    min_gradient: f64,
) -> Option<(f64, f64)> {
    if half_len_px < 3 {
        return None;
    }
    let len = usize::try_from(2_i32.checked_mul(half_len_px)?.checked_add(1)?).ok()?;
    let mut profile = Vec::with_capacity(len);
    for k in -half_len_px..=half_len_px {
        let kf = f64::from(k);
        profile.push(frame.sample_bilinear(origin.0 + dir.0 * kf, origin.1 + dir.1 * kf)?);
    }

    let mut grads = vec![0.0_f64; len];
    let mut best_idx = 0usize;
    let mut best_grad = 0.0_f64;

    for i in 1..(len.saturating_sub(1)) {
        let prev = *profile.get(i.saturating_sub(1))?;
        let next = *profile.get(i.saturating_add(1))?;
        let g = ((next - prev) * 0.5).abs();
        if let Some(slot) = grads.get_mut(i) {
            *slot = g;
        }
        if g > best_grad {
            best_grad = g;
            best_idx = i;
        }
    }

    if best_grad < min_gradient || best_idx < 2 || best_idx.saturating_add(2) >= len {
        return None;
    }

    let g_prev = *grads.get(best_idx.saturating_sub(1))?;
    let g_curr = *grads.get(best_idx)?;
    let g_next = *grads.get(best_idx.saturating_add(1))?;
    let denom = g_prev - 2.0 * g_curr + g_next;
    let sub = if denom < -1e-6 { (0.5 * (g_prev - g_next) / denom).clamp(-0.5, 0.5) } else { 0.0 };

    #[allow(clippy::cast_precision_loss)]
    let t = (best_idx as f64) - f64::from(half_len_px) + sub;
    Some((origin.0 + dir.0 * t, origin.1 + dir.1 * t))
}

/// Normalised 2D line `a*x + b*y + c = 0` with `a^2 + b^2 = 1`.
#[derive(Debug, Clone, Copy)]
struct Line2D {
    a: f64,
    b: f64,
    c: f64,
}

impl Line2D {
    fn dist(self, p: (f64, f64)) -> f64 {
        (self.a * p.0 + self.b * p.1 + self.c).abs()
    }

    fn intersect(self, other: Self) -> Option<(f64, f64)> {
        let det = self.a * other.b - other.a * self.b;
        if det.abs() < 1e-8 {
            return None;
        }
        Some((
            (self.b * other.c - other.b * self.c) / det,
            (other.a * self.c - self.a * other.c) / det,
        ))
    }
}

/// Huber iteratively reweighted least-squares (IRLS) line fit, robust against nozzle
/// shadows and chipped component edges.
fn fit_line_huber(points: &[(f64, f64)], delta: f64) -> Option<(Line2D, f64)> {
    if points.len() < 3 {
        return None;
    }
    let mut weights = vec![1.0_f64; points.len()];
    let mut line = Line2D { a: 1.0, b: 0.0, c: 0.0 };

    for _ in 0..5 {
        let w_sum: f64 = weights.iter().sum();
        if w_sum <= 1e-9 {
            return None;
        }
        let mx = points.iter().zip(&weights).map(|(p, w)| p.0 * w).sum::<f64>() / w_sum;
        let my = points.iter().zip(&weights).map(|(p, w)| p.1 * w).sum::<f64>() / w_sum;

        let (mut sxx, mut syy, mut sxy) = (0.0, 0.0, 0.0);
        for (p, &w) in points.iter().zip(&weights) {
            let dx = p.0 - mx;
            let dy = p.1 - my;
            sxx += w * dx * dx;
            syy += w * dy * dy;
            sxy += w * dx * dy;
        }
        let theta = 0.5 * (2.0 * sxy).atan2(sxx - syy);
        let a = -theta.sin();
        let b = theta.cos();
        let c = -(a * mx + b * my);
        line = Line2D { a, b, c };

        for (p, w) in points.iter().zip(&mut weights) {
            let r = line.dist(*p);
            *w = if r <= delta { 1.0 } else { delta / r };
        }
    }

    #[allow(clippy::cast_precision_loss)]
    let rms =
        (points.iter().map(|p| line.dist(*p).powi(2)).sum::<f64>() / (points.len() as f64)).sqrt();
    Some((line, rms))
}

/// Kåsa algebraic circle fit `(cx, cy, radius_px, rms_residual_px)`.
fn fit_circle_kasa(points: &[(f64, f64)]) -> Option<(f64, f64, f64, f64)> {
    if points.len() < 6 {
        return None;
    }
    #[allow(clippy::cast_precision_loss)]
    let n = points.len() as f64;
    let mx = points.iter().map(|p| p.0).sum::<f64>() / n;
    let my = points.iter().map(|p| p.1).sum::<f64>() / n;

    let (mut suu, mut suv, mut svv, mut suuu, mut svvv, mut suvv, mut svuu) =
        (0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0);
    for &(x, y) in points {
        let u = x - mx;
        let v = y - my;
        let uu = u * u;
        let vv = v * v;
        suu += uu;
        svv += vv;
        suv += u * v;
        suuu += uu * u;
        svvv += vv * v;
        suvv += u * vv;
        svuu += v * uu;
    }

    let det = suu * svv - suv * suv;
    if det.abs() < 1e-9 {
        return None;
    }
    let rhs1 = 0.5 * (suuu + suvv);
    let rhs2 = 0.5 * (svvv + svuu);
    let uc = (rhs1 * svv - rhs2 * suv) / det;
    let vc = (suu * rhs2 - suv * rhs1) / det;
    let r = (uc * uc + vc * vc + (suu + svv) / n).sqrt();
    let cx = mx + uc;
    let cy = my + vc;

    let rms = (points
        .iter()
        .map(|p| {
            let dr = (p.0 - cx).hypot(p.1 - cy) - r;
            dr * dr
        })
        .sum::<f64>()
        / n)
        .sqrt();

    Some((cx, cy, r, rms))
}

/// Otsu threshold over an ROI without slice indexing.
fn otsu_threshold(frame: &GrayFrame, roi: Option<Roi>) -> Option<u8> {
    let (x0, y0, x1, y1) = frame.clip_roi(roi)?;
    let mut hist = [0u64; 256];
    let mut total = 0u64;
    for y in y0..y1 {
        for x in x0..x1 {
            if let Some(px) = frame.pixel(x, y) {
                if let Some(slot) = hist.get_mut(usize::from(px)) {
                    *slot = slot.saturating_add(1);
                }
                total = total.saturating_add(1);
            }
        }
    }
    if total == 0 {
        return None;
    }

    #[allow(clippy::cast_precision_loss)]
    let total_f = total as f64;
    let mut sum_all = 0.0_f64;
    for (i, &c) in hist.iter().enumerate() {
        #[allow(clippy::cast_precision_loss)]
        {
            sum_all += (i as f64) * (c as f64);
        }
    }

    let mut w_bg = 0.0_f64;
    let mut sum_bg = 0.0_f64;
    let mut max_var = -1.0_f64;
    let mut best_t = 128u8;

    for (t, &c) in hist.iter().enumerate() {
        #[allow(clippy::cast_precision_loss)]
        let cf = c as f64;
        w_bg += cf;
        if w_bg <= 0.0 {
            continue;
        }
        let w_fg = total_f - w_bg;
        if w_fg <= 0.0 {
            break;
        }
        #[allow(clippy::cast_precision_loss)]
        {
            sum_bg += (t as f64) * cf;
        }
        let m_bg = sum_bg / w_bg;
        let m_fg = (sum_all - sum_bg) / w_fg;
        let var = w_bg * w_fg * (m_bg - m_fg).powi(2);
        if var > max_var {
            max_var = var;
            best_t = u8::try_from(t).unwrap_or(128);
        }
    }
    Some(best_t)
}

/// Detect a circular PCB fiducial around `seed_px` with expected radius `expected_radius_px`
/// using 36 radial sub-pixel calipers + Kåsa circle fit.
#[must_use]
pub fn detect_fiducial_subpixel(
    frame: &GrayFrame,
    seed_px: (f64, f64),
    expected_radius_px: f64,
    radius_tol_px: f64,
    min_gradient: f64,
) -> MatchOutcome {
    if !expected_radius_px.is_finite() || expected_radius_px < 3.0 {
        return MatchOutcome::Error("expected_radius_px must be >= 3.0".to_owned());
    }

    // Step 1: local weighted centroid inside a search box to refine seed before calipers
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let half_box = (expected_radius_px * 1.8).ceil().max(8.0) as u32;
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let sx = seed_px.0.max(0.0) as u32;
    #[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
    let sy = seed_px.1.max(0.0) as u32;
    let roi = Some(Roi {
        x: sx.saturating_sub(half_box),
        y: sy.saturating_sub(half_box),
        width: half_box.saturating_mul(2),
        height: half_box.saturating_mul(2),
    });

    let Some(thresh) = otsu_threshold(frame, roi) else {
        return MatchOutcome::NotFound;
    };
    let Some((x0, y0, x1, y1)) = frame.clip_roi(roi) else {
        return MatchOutcome::NotFound;
    };

    let (mut m00, mut m10, mut m01) = (0.0_f64, 0.0_f64, 0.0_f64);
    for y in y0..y1 {
        for x in x0..x1 {
            if let Some(px) = frame.pixel(x, y) {
                if px > thresh {
                    let w = f64::from(px - thresh);
                    m00 += w;
                    m10 += w * f64::from(x);
                    m01 += w * f64::from(y);
                }
            }
        }
    }
    if m00 <= 1.0 {
        return MatchOutcome::NotFound;
    }
    let cx0 = m10 / m00;
    let cy0 = m01 / m00;

    // Step 2: 36 radial sub-pixel edge calipers
    #[allow(clippy::cast_possible_truncation)]
    let search_half = (expected_radius_px * 0.4).ceil().clamp(4.0, 20.0) as i32;
    let mut edge_pts = Vec::with_capacity(36);
    for k in 0..36 {
        let rad = (f64::from(k) * 10.0).to_radians();
        let dir = (rad.cos(), rad.sin());
        let start = (cx0 + dir.0 * expected_radius_px, cy0 + dir.1 * expected_radius_px);
        if let Some(pt) = find_subpixel_edge_on_ray(frame, start, dir, search_half, min_gradient) {
            edge_pts.push(pt);
        }
    }

    if edge_pts.len() < 18 {
        return MatchOutcome::NotFound;
    }

    let Some((cx, cy, r_fit, rms_px)) = fit_circle_kasa(&edge_pts) else {
        return MatchOutcome::NotFound;
    };
    if (r_fit - expected_radius_px).abs() > radius_tol_px {
        return MatchOutcome::NotFound;
    }

    #[allow(clippy::cast_precision_loss)]
    let hit_ratio = (edge_pts.len() as f64) / 36.0;
    let fit_quality = 1.0 / (1.0 + rms_px);
    let score = (0.5 * hit_ratio + 0.5 * fit_quality).clamp(0.0, 1.0);
    // Genuine uncertainty from Kåsa RMS residual (floored at 0.02 px sensor quantisation)
    let sigma = rms_px.max(0.02);

    MatchOutcome::Found(Detection {
        position_px: (cx, cy),
        angle_deg: 0.0,
        sigma_px: (sigma, sigma),
        score,
    })
}

/// Detect an SMD chip component's sub-pixel centre and rotation angle inside `roi` via
/// Otsu PCA initialisation + 4-side sub-pixel caliper rakes + Huber IRLS line fitting.
#[must_use]
pub fn align_chip_subpixel(
    frame: &GrayFrame,
    roi: Option<Roi>,
    bright_on_dark: bool,
    min_gradient: f64,
) -> MatchOutcome {
    let Some(thresh) = otsu_threshold(frame, roi) else {
        return MatchOutcome::NotFound;
    };
    let Some((x0, y0, x1, y1)) = frame.clip_roi(roi) else {
        return MatchOutcome::NotFound;
    };

    // Step 1: Foreground moments (m00, centroid, covariance -> initial PCA orientation)
    let (mut n, mut sx, mut sy) = (0.0_f64, 0.0_f64, 0.0_f64);
    for y in y0..y1 {
        for x in x0..x1 {
            if let Some(px) = frame.pixel(x, y) {
                let fg = if bright_on_dark { px > thresh } else { px < thresh };
                if fg {
                    n += 1.0;
                    sx += f64::from(x);
                    sy += f64::from(y);
                }
            }
        }
    }
    if n < 25.0 {
        return MatchOutcome::NotFound;
    }
    let cx0 = sx / n;
    let cy0 = sy / n;

    let (mut mu20, mut mu02, mut mu11) = (0.0_f64, 0.0_f64, 0.0_f64);
    for y in y0..y1 {
        for x in x0..x1 {
            if let Some(px) = frame.pixel(x, y) {
                let fg = if bright_on_dark { px > thresh } else { px < thresh };
                if fg {
                    let dx = f64::from(x) - cx0;
                    let dy = f64::from(y) - cy0;
                    mu20 += dx * dx;
                    mu02 += dy * dy;
                    mu11 += dx * dy;
                }
            }
        }
    }
    let theta0 = 0.5 * (2.0 * mu11).atan2(mu20 - mu02);
    let ux = theta0.cos();
    let uy = theta0.sin();
    let vx = -uy;
    let vy = ux;

    // Project foreground pixels onto PCA axes to find initial oriented bounding box
    let (mut min_u, mut max_u) = (f64::INFINITY, f64::NEG_INFINITY);
    let (mut min_v, mut max_v) = (f64::INFINITY, f64::NEG_INFINITY);
    for y in y0..y1 {
        for x in x0..x1 {
            if let Some(px) = frame.pixel(x, y) {
                let fg = if bright_on_dark { px > thresh } else { px < thresh };
                if fg {
                    let dx = f64::from(x) - cx0;
                    let dy = f64::from(y) - cy0;
                    let pu = dx * ux + dy * uy;
                    let pv = dx * vx + dy * vy;
                    min_u = min_u.min(pu);
                    max_u = max_u.max(pu);
                    min_v = min_v.min(pv);
                    max_v = max_v.max(pv);
                }
            }
        }
    }

    let half_u = 0.5 * (max_u - min_u);
    let half_v = 0.5 * (max_v - min_v);
    if half_u < 4.0 || half_v < 4.0 {
        return MatchOutcome::NotFound;
    }

    let mid_u = 0.5 * (min_u + max_u);
    let mid_v = 0.5 * (min_v + max_v);
    let box_cx = cx0 + mid_u * ux + mid_v * vx;
    let box_cy = cy0 + mid_u * uy + mid_v * vy;

    // Four corners in CCW order around oriented box
    let corner = |su: f64, sv: f64| -> (f64, f64) {
        (box_cx + su * ux + sv * vx, box_cy + su * uy + sv * vy)
    };
    let box_corners = [
        corner(-half_u, -half_v),
        corner(half_u, -half_v),
        corner(half_u, half_v),
        corner(-half_u, half_v),
    ];

    // Step 2: 12 sub-pixel calipers per side (15%..85% away from rounded corners) + Huber IRLS
    let samples_per_side = 12usize;
    let mut lines = Vec::with_capacity(4);
    let mut rms_acc = 0.0_f64;
    let mut total_hits = 0usize;

    for side in 0..4 {
        let Some(&p0) = box_corners.get(side) else {
            return MatchOutcome::NotFound;
        };
        let Some(&p1) = box_corners.get((side + 1) % 4) else {
            return MatchOutcome::NotFound;
        };
        let ex = p1.0 - p0.0;
        let ey = p1.1 - p0.1;
        let elen = ex.hypot(ey);
        if elen < 6.0 {
            return MatchOutcome::NotFound;
        }
        let mut nx = ey / elen;
        let mut ny = -ex / elen;
        let mx = 0.5 * (p0.0 + p1.0);
        let my = 0.5 * (p0.1 + p1.1);
        if nx * (mx - box_cx) + ny * (my - box_cy) < 0.0 {
            nx = -nx;
            ny = -ny;
        }

        let mut side_pts = Vec::with_capacity(samples_per_side);
        for s in 0..samples_per_side {
            #[allow(clippy::cast_precision_loss)]
            let frac = 0.15 + 0.70 * ((s as f64) / ((samples_per_side - 1) as f64));
            let origin = (p0.0 + frac * ex, p0.1 + frac * ey);
            if let Some(pt) = find_subpixel_edge_on_ray(frame, origin, (nx, ny), 8, min_gradient) {
                side_pts.push(pt);
            }
        }
        total_hits = total_hits.saturating_add(side_pts.len());
        let Some((line, rms)) = fit_line_huber(&side_pts, 1.0) else {
            return MatchOutcome::NotFound;
        };
        rms_acc += rms;
        lines.push(line);
    }

    // Step 3: intersect consecutive fitted lines -> exact sub-pixel corners
    let (Some(&l0), Some(&l1), Some(&l2), Some(&l3)) =
        (lines.first(), lines.get(1), lines.get(2), lines.get(3))
    else {
        return MatchOutcome::NotFound;
    };
    let (Some(c0), Some(c1), Some(c2), Some(c3)) =
        (l0.intersect(l1), l1.intersect(l2), l2.intersect(l3), l3.intersect(l0))
    else {
        return MatchOutcome::NotFound;
    };

    let cx = 0.25 * (c0.0 + c1.0 + c2.0 + c3.0);
    let cy = 0.25 * (c0.1 + c1.1 + c2.1 + c3.1);

    let d01 = (c1.0 - c0.0, c1.1 - c0.1);
    let d12 = (c2.0 - c1.0, c2.1 - c1.1);
    let raw_deg = if d01.0.hypot(d01.1) >= d12.0.hypot(d12.1) {
        d01.1.atan2(d01.0).to_degrees()
    } else {
        d12.1.atan2(d12.0).to_degrees()
    };

    let mut angle_deg = raw_deg;
    while angle_deg <= -90.0 {
        angle_deg += 180.0;
    }
    while angle_deg > 90.0 {
        angle_deg -= 180.0;
    }

    let mean_rms = rms_acc * 0.25;
    #[allow(clippy::cast_precision_loss)]
    let hit_ratio = (total_hits as f64) / ((4 * samples_per_side) as f64);
    let score = (0.5 * hit_ratio + 0.5 / (1.0 + mean_rms)).clamp(0.0, 1.0);
    let sigma = mean_rms.max(0.02);

    MatchOutcome::Found(Detection {
        position_px: (cx, cy),
        angle_deg,
        sigma_px: (sigma, sigma),
        score,
    })
}
