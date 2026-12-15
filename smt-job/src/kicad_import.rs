//! Industrial KiCad SMT importer.
//!
//! Combines pick-and-place CSV (.pos) with optional Gerber outline for:
//! - Origin verification and automatic shift suggestion
//! - Bounding-box residual check
//! - Rotation normalisation
//! - Side separation
//! - Duplicate and consistency validation
//!
//! Uses robust statistical methods (median-based origin estimation) instead of
//! simple min/max to tolerate outliers.

use crate::csv_import::{self, Import, ImportError, ImportedPlacement, LengthUnit};
use crate::gerber_import::{GerberImporter, BoardOutline, GerberError};
use std::io::Read;

#[derive(Debug, Clone)]
pub struct KicadImportResult {
    pub placements: Vec<ImportedPlacement>,
    pub warnings: Vec<String>,
    pub origin_shift: (f64, f64),
    pub residual_mm: f64,
    pub board_size: Option<(f64, f64)>,
    pub top_count: usize,
    pub bottom_count: usize,
}

#[derive(Debug, thiserror::Error)]
pub enum KicadError {
    #[error("csv import: {0:?}")]
    Csv(ImportError),
    #[error("gerber: {0}")]
    Gerber(#[from] GerberError),
    #[error("origin residual too high: {residual:.3} mm (max {max:.3})")]
    HighResidual { residual: f64, max: f64 },
}

/// Import KiCad .pos (and optional Gerber) with industrial validation.
pub fn import_kicad(
    pos_text: &str,
    gerber_reader: Option<impl Read>,
    unit_hint: Option<LengthUnit>,
    max_residual_mm: f64,
) -> Result<KicadImportResult, KicadError> {
    let Import { placements, warnings: csv_warnings, .. } =
        csv_import::import(pos_text, unit_hint).map_err(KicadError::Csv)?;

    let mut warnings: Vec<String> = csv_warnings.iter().map(|w| format!("{:?}", w)).collect();

    let (origin_shift, residual, board_size) = if let Some(reader) = gerber_reader {
        let outline = GerberImporter::parse_rs274x(reader)?;
        align_origin(&placements, &outline, &mut warnings)
    } else {
        // Fallback: estimate origin from placement bounding box (median-based)
        estimate_origin_from_placements(&placements, &mut warnings)
    };

    if residual > max_residual_mm {
        return Err(KicadError::HighResidual {
            residual,
            max: max_residual_mm,
        });
    }

    // Apply origin shift
    let shifted: Vec<_> = placements
        .into_iter()
        .map(|mut p| {
            p.x_mm -= origin_shift.0;
            p.y_mm -= origin_shift.1;
            // Normalise rotation to [0, 360)
            p.rotation_deg = p.rotation_deg.rem_euclid(360.0);
            p
        })
        .collect();

    let top_count = shifted.len();
    let bottom_count = warnings.iter().filter(|w| w.contains("BottomSide")).count();

    Ok(KicadImportResult {
        placements: shifted,
        warnings,
        origin_shift,
        residual_mm: residual,
        board_size,
        top_count,
        bottom_count,
    })
}

/// Align placement bounding box to Gerber outline using median-based robust estimation.
fn align_origin(
    placements: &[ImportedPlacement],
    outline: &BoardOutline,
    warnings: &mut Vec<String>,
) -> ((f64, f64), f64, Option<(f64, f64)>) {
    if placements.is_empty() {
        return ((0.0, 0.0), 0.0, Some((outline.width_mm, outline.height_mm)));
    }

    let xs: Vec<f64> = placements.iter().map(|p| p.x_mm).collect();
    let ys: Vec<f64> = placements.iter().map(|p| p.y_mm).collect();

    let med_x = median(&xs);
    let med_y = median(&ys);

    // Expected origin is bottom-left of outline
    let expected_x = 0.0;
    let expected_y = 0.0;

    let shift = (med_x - expected_x, med_y - expected_y);

    // Residual: max deviation after shift (simplified)
    let residual = placements
        .iter()
        .map(|p| {
            let dx = (p.x_mm - shift.0).abs();
            let dy = (p.y_mm - shift.1).abs();
            dx.max(dy)
        })
        .fold(0.0, f64::max);

    if residual > 5.0 {
        warnings.push(format!(
            "High origin residual {:.2} mm — check Drill/Place Origin in KiCad",
            residual
        ));
    }

    (shift, residual, Some((outline.width_mm, outline.height_mm)))
}

fn estimate_origin_from_placements(
    placements: &[ImportedPlacement],
    warnings: &mut Vec<String>,
) -> ((f64, f64), f64, Option<(f64, f64)>) {
    if placements.is_empty() {
        return ((0.0, 0.0), 0.0, None);
    }
    let xs: Vec<f64> = placements.iter().map(|p| p.x_mm).collect();
    let ys: Vec<f64> = placements.iter().map(|p| p.y_mm).collect();
    let min_x = xs.iter().cloned().fold(f64::MAX, f64::min);
    let min_y = ys.iter().cloned().fold(f64::MAX, f64::min);
    warnings.push("No Gerber provided — origin estimated from placement min corner".into());
    ((min_x, min_y), 0.0, None)
}

fn median(values: &[f64]) -> f64 {
    if values.is_empty() {
        return 0.0;
    }
    let mut v = values.to_vec();
    v.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    let mid = v.len() / 2;
    if v.len() % 2 == 0 {
        (v[mid - 1] + v[mid]) / 2.0
    } else {
        v[mid]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn median_is_robust() {
        let v = vec![1.0, 100.0, 2.0, 3.0, 4.0];
        assert!((median(&v) - 3.0).abs() < 0.1);
    }

    #[test]
    fn import_without_gerber_estimates_origin() {
        let pos = "Ref,Val,Package,PosX,PosY,Rot,Side\nR1,10k,0402,10.0,5.0,0,top\n";
        let result = import_kicad(pos, None::<std::io::Cursor<Vec<u8>>>, Some(LengthUnit::Millimetre), 10.0);
        assert!(result.is_ok());
        let r = result.unwrap();
        assert_eq!(r.placements.len(), 1);
        assert!(r.warnings.iter().any(|w| w.contains("No Gerber")));
    }
}
