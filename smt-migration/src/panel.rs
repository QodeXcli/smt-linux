//! `pbsj.txt` — panelize data (`拼版数据`).
//!
//! # This is not a height-warping grid
//!
//! The reverse-engineering report described `pbsj.txt` as a *"PCB table height-warping
//! grid, 100-point surface matrix"*, and the migration plan carried a blocking gap for
//! its *"100 missing Z values"*. The real file shows that description is wrong. It is a
//! **panel array**: 100 board positions in a 10 × 10 layout, each with an X and a Y and
//! nothing else. There are no Z values, missing or otherwise — board-height correction
//! is simply not a feature this file represents.
//!
//! ```text
//! 1,-62.37,-212.68,修改,     board 1 at (-62.37, -212.68)
//! 100,10.00,-297.92,修改,    board 100 at (10.00, -297.92)
//! ```
//!
//! The `修改` ("modify") field is a per-position UI flag, not a coordinate.

use crate::record::{FieldError, Fields};
use crate::section::SectionedFile;

/// One board position in the panel array.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PanelPosition {
    /// 1-based position index.
    pub index: i64,
    /// Board X, millimetres.
    pub x_mm: f64,
    /// Board Y, millimetres.
    pub y_mm: f64,
}

/// The parsed panel array.
#[derive(Debug, Clone, PartialEq)]
pub struct PanelFile {
    /// Every board position, in file order.
    pub positions: Vec<PanelPosition>,
}

/// Parse `pbsj.txt`.
///
/// # Errors
/// [`FieldError`] if a position's X or Y is malformed.
pub fn parse(text: &str) -> Result<PanelFile, FieldError> {
    let file = SectionedFile::parse(text);
    let mut positions = Vec::new();
    let Some(section) = file.primary() else {
        return Ok(PanelFile { positions });
    };
    for (line, record) in section.rows() {
        let f = Fields::split(*line, record);
        // Skip a row that has no X (an unconfigured position), rather than erroring.
        let Some(x_mm) = f.f64_opt(1)? else {
            continue;
        };
        positions.push(PanelPosition { index: f.i64(0)?, x_mm, y_mm: f.f64(2)? });
    }
    Ok(PanelFile { positions })
}

impl PanelFile {
    /// The panel's bounding box as `((min_x, min_y), (max_x, max_y))`, or `None` when
    /// empty. Useful for sanity-checking against the machine's workspace.
    #[must_use]
    pub fn bounds(&self) -> Option<((f64, f64), (f64, f64))> {
        let first = self.positions.first()?;
        let mut min = (first.x_mm, first.y_mm);
        let mut max = (first.x_mm, first.y_mm);
        for p in &self.positions {
            min.0 = min.0.min(p.x_mm);
            min.1 = min.1.min(p.y_mm);
            max.0 = max.0.max(p.x_mm);
            max.1 = max.1.max(p.y_mm);
        }
        Some((min, max))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "===***拼版数据***===\r\n\
        1,-62.37,-212.68,修改,\r\n\
        2,-54.38,-212.65,修改,\r\n\
        100,10.00,-297.92,修改,\r\n";

    #[test]
    fn parses_positions_without_inventing_a_z() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.positions.len(), 3);
        assert_eq!(f.positions[0].index, 1);
        assert_eq!(f.positions[0].x_mm, -62.37);
        assert_eq!(f.positions[0].y_mm, -212.68);
        // There is deliberately no z field on PanelPosition — it does not exist.
    }

    #[test]
    fn bounds_span_the_panel() {
        let f = parse(SAMPLE).expect("parses");
        let ((min_x, min_y), (max_x, max_y)) = f.bounds().expect("non-empty");
        assert_eq!(min_x, -62.37);
        assert_eq!(max_x, 10.00);
        assert_eq!(min_y, -297.92);
        assert_eq!(max_y, -212.65);
    }
}
