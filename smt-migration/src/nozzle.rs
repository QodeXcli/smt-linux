//! `xzsj.txt` — per-head nozzle table.
//!
//! This file answers the question the migration plan flagged as a blocking hazard:
//! *how does the machine know which nozzle is fitted?* The answer is that it does not
//! sense it — it is **configured per head**, one row per head station:
//!
//! ```text
//! 501,-24.4,0.1,0.05     head 1: nozzle 501, Z baseline -24.4, offset (+0.1, +0.05)
//! 无,-25,0.1,-1.1        head N: 无 = "none", an empty station
//! ```
//!
//! The real machine has **8 heads** (the owner confirmed); the file carries 12 rows,
//! so the surplus are spare/empty stations. `无` ("none") marks an unfitted head, and
//! its offsets must never be used to place a part.
//!
//! Because the fitted nozzle is operator-configured rather than sensed, a wrong entry
//! here is silent: the machine will place with head N believing it carries nozzle 503
//! when 505 is fitted, and every placement on that head is off by the offset difference.
//! That residual is recorded in `smt_contract::safety_state::SafetyResidual` and is not
//! closed by having this file — only by the operator keeping it correct.

use crate::record::{FieldError, Fields};
use crate::section::SectionedFile;

/// One head station's nozzle configuration.
#[derive(Debug, Clone, PartialEq)]
pub struct HeadStation {
    /// 1-based head index (row order in the file).
    pub head: usize,
    /// The fitted nozzle number (e.g. 501/503/505), or `None` when the station is `无`.
    pub nozzle: Option<u16>,
    /// Z baseline for this head, millimetres.
    pub z_baseline_mm: f64,
    /// X offset from the head reference, millimetres.
    pub offset_x_mm: f64,
    /// Y offset from the head reference, millimetres.
    pub offset_y_mm: f64,
}

impl HeadStation {
    /// Whether this station is fitted with a nozzle.
    #[must_use]
    pub fn is_fitted(&self) -> bool {
        self.nozzle.is_some()
    }
}

/// The parsed head table.
#[derive(Debug, Clone, PartialEq)]
pub struct NozzleFile {
    /// One entry per head row in the file (fitted and empty alike).
    pub heads: Vec<HeadStation>,
    /// Trailing scalar values after the table (`6`, `True,True` in the real file),
    /// preserved verbatim since their meaning is undocumented.
    pub trailer: Vec<String>,
}

impl NozzleFile {
    /// Only the fitted head stations.
    pub fn fitted(&self) -> impl Iterator<Item = &HeadStation> {
        self.heads.iter().filter(|h| h.is_fitted())
    }
}

/// The legacy "none" marker for an empty head.
const NONE_MARKER: &str = "无";

/// Parse `xzsj.txt`.
///
/// # Errors
/// [`FieldError`] if a fitted head's Z or offsets are malformed. A row is treated as a
/// head only if its first field is a nozzle number or the `无` marker; anything else
/// (the trailing `6` / `True,True`) is preserved as trailer.
pub fn parse(text: &str) -> Result<NozzleFile, FieldError> {
    let file = SectionedFile::parse(text);
    let mut heads = Vec::new();
    let mut trailer = Vec::new();
    let mut head_index = 0usize;

    let Some(section) = file.primary() else {
        return Ok(NozzleFile { heads, trailer });
    };

    for (line, record) in section.rows() {
        let f = Fields::split(*line, record);
        let first = f.text(0)?;
        let is_none = first == NONE_MARKER;
        let is_nozzle = first.parse::<u16>().is_ok();
        // A head row carries the full nozzle/Z/offX/offY set. The trailing scalars
        // (`6`, `True,True`) parse as a number or bool but have too few columns to be a
        // head, so column count — not just the first field — decides.
        let is_head_row = (is_none || is_nozzle) && f.len() >= 4;
        if !is_head_row {
            trailer.push((*record).to_owned());
            continue;
        }
        head_index += 1;
        heads.push(HeadStation {
            head: head_index,
            nozzle: if is_none { None } else { first.parse::<u16>().ok() },
            z_baseline_mm: f.f64(1)?,
            offset_x_mm: f.f64(2)?,
            offset_y_mm: f.f64(3)?,
        });
    }
    Ok(NozzleFile { heads, trailer })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "501,-24.4,0.1,0.05\r\n\
        503,-24,0.1,0\r\n\
        无,-25,0.1,-1.1\r\n\
        505,-24.5,0.1,0\r\n\
        6\r\n\
        True,True\r\n";

    #[test]
    fn fitted_and_empty_heads_are_distinguished() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.heads.len(), 4);
        assert_eq!(f.heads[0].nozzle, Some(501));
        assert_eq!(f.heads[0].head, 1);
        assert!(!f.heads[2].is_fitted(), "无 is an empty station");
        assert_eq!(f.fitted().count(), 3);
    }

    #[test]
    fn an_empty_head_still_records_its_baseline_but_no_nozzle() {
        let f = parse(SAMPLE).expect("parses");
        let empty = &f.heads[2];
        assert_eq!(empty.nozzle, None);
        assert_eq!(empty.z_baseline_mm, -25.0);
    }

    #[test]
    fn trailing_scalars_are_preserved_not_parsed_as_heads() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.trailer, vec!["6".to_string(), "True,True".to_string()]);
        assert_eq!(f.heads.len(), 4, "the trailer must not inflate the head count");
    }
}
