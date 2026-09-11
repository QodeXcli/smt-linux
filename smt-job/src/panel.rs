//! The panel array embedded in the job file (`拼板数据` / `拼版数据` section).
//!
//! A panel is a carrier holding several copies of the same board. Each row is one copy
//! position; the placement list is applied at every position, so a job of *N*
//! placements on a panel of *M* positions is *N × M* physical placements.
//!
//! ```text
//! 1,-118.56,-192.62,修改,False,
//! │ └x────┘ └y────┘ │    └ 不贴 — do NOT place this copy
//! index             └ 修改原点 (UI button label)
//! ```
//!
//! Columns 0–2 (index, X, Y) match [`smt_migration::panel::PanelPosition`] exactly.
//!
//! The trailing boolean (column 4) is **不贴 — "do not place"**, per the vendor
//! application's `makeup` tab, which renders this column as a per-copy checkbox next to
//! the same X/Y values (`docs/VENDOR-APP-FEATURES.md` §3.4). It is the **bad-board skip
//! mark**: a panel copy whose board failed inspection is ticked so the machine flies over
//! it. `False` throughout the real data, i.e. every copy is placed.
//!
//! It is parsed as [`PanelInstance::do_not_place`] and still **not** used to gate anything
//! in this crate: dropping copies is a planner decision, and the planner does not yet
//! model per-copy skipping. Carrying it correctly named is the prerequisite.

use smt_migration::record::{FieldError, Fields};
use smt_migration::section::Section;

/// One board copy position in the panel.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct PanelInstance {
    /// 1-based position index.
    pub index: i64,
    /// Copy origin X, millimetres.
    pub x_mm: f64,
    /// Copy origin Y, millimetres.
    pub y_mm: f64,
    /// 不贴 (column 4): `true` means **do not place this copy** — the bad-board skip
    /// mark. `False` throughout the real data. Carried verbatim, not acted on here.
    pub do_not_place: bool,
}

/// The panel array: every copy position, in file order.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct PanelArray {
    positions: Vec<PanelInstance>,
}

impl PanelArray {
    /// Parse the panel-array section. A row with no X coordinate is skipped.
    ///
    /// # Errors
    /// [`FieldError`] naming the line if a present coordinate column is malformed.
    pub fn parse_section(section: &Section<'_>) -> Result<Self, FieldError> {
        let mut positions = Vec::new();
        for (line, record) in section.rows() {
            let f = Fields::split(*line, record);
            let Some(x_mm) = f.f64_opt(1)? else {
                continue;
            };
            positions.push(PanelInstance {
                index: f.i64(0)?,
                x_mm,
                y_mm: f.f64(2)?,
                // Absent ⇒ placed. Unlike a placement row, a panel copy with no flag is
                // an ordinary copy: the section lists the copies that exist, and the flag
                // is the exception marked on one of them.
                do_not_place: f.bool_opt(4).unwrap_or(false),
            });
        }
        Ok(PanelArray { positions })
    }

    /// Every copy position, in file order.
    #[must_use]
    pub fn positions(&self) -> &[PanelInstance] {
        &self.positions
    }

    /// The number of copies in the panel. A single-board job still has one position (or
    /// none, if the section was empty — see [`PanelArray::is_single_board`]).
    #[must_use]
    pub fn len(&self) -> usize {
        self.positions.len()
    }

    /// `true` when the panel carries no positions at all.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.positions.is_empty()
    }

    /// `true` when the array holds zero or one position, i.e. there is no real
    /// panelisation to multiply the placement list across.
    #[must_use]
    pub fn is_single_board(&self) -> bool {
        self.positions.len() <= 1
    }

    /// The bounding box of the copy origins as `((min_x, min_y), (max_x, max_y))`, or
    /// `None` when empty. Useful for sanity-checking against the machine's workspace.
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
    use smt_migration::section::SectionedFile;

    fn section(text: &str) -> Section<'_> {
        SectionedFile::parse(text).sections().first().cloned().expect("one section")
    }

    const SAMPLE: &str = "===***拼板数据***===\r\n\
        1,-118.56,-192.62,修改,False,\r\n\
        2,-101.06,-192.59,修改,False,\r\n\
        40,4.19,-292.48,修改,False,\r\n";

    #[test]
    fn parses_positions() {
        let a = PanelArray::parse_section(&section(SAMPLE)).expect("parses");
        assert_eq!(a.len(), 3);
        assert!(!a.is_single_board());
        assert_eq!(a.positions()[0].index, 1);
        assert_eq!(a.positions()[0].x_mm, -118.56);
        assert!(!a.positions()[0].do_not_place, "False means the copy IS placed");
    }

    #[test]
    fn bounds_spans_all_positions() {
        let a = PanelArray::parse_section(&section(SAMPLE)).expect("parses");
        let ((minx, miny), (maxx, maxy)) = a.bounds().expect("non-empty");
        assert_eq!(minx, -118.56);
        assert_eq!(maxx, 4.19);
        assert_eq!(miny, -292.48);
        assert_eq!(maxy, -192.59);
    }

    #[test]
    fn empty_array_is_single_board() {
        let a = PanelArray::default();
        assert!(a.is_empty());
        assert!(a.is_single_board());
        assert!(a.bounds().is_none());
    }
}
