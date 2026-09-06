//! The placement list: one [`ComponentTask`] per row of the `贴放文件` section.
//!
//! ## Row layout (17 data columns, from the real files)
//!
//! ```text
//! 1,SOT-363-6_.../L2N7002DW1T1G,-1.24,-1.46,90,27,4,2,3,运行,试贴,读取,删除,上移,下移,True,U4,
//! │ └ package/part ───────────┘ └x─┘ └y──┘ │  │  │ │ │ └────── UI button labels ─────┘ │    └ refdes
//! seq                                       θ  fdr └──┬──┘  (constant, not data)      enabled
//! ```
//!
//! | Col | Meaning | Confidence |
//! |-----|---------|------------|
//! | 0 | sequence index (1-based) | confirmed |
//! | 1 | `package/part` (split on first `/`) | confirmed |
//! | 2,3 | component X,Y on the board, mm | confirmed |
//! | 4 | rotation, degrees (0/90/180/270/360) | confirmed |
//! | 5 | feeder number → resolves in the feeder table | confirmed (cross-checked) |
//! | 6,7,8 | three integers, 8 preserved as negative | **unconfirmed** |
//! | 9..14 | `运行 试贴 读取 删除 上移 下移` UI labels | constant, not data |
//! | 15 | enabled (`True`/`False`) | confirmed |
//! | 16 | reference designator (`U4`, `R6`, `C1`) | confirmed |

use smt_migration::record::{FieldError, Fields};

/// The three placement integers whose meaning the legacy report does not pin down.
///
/// Candidate readings, none confirmed: with 8 heads and up to 8 nozzle types on this
/// machine, `a`/`b` plausibly select a head and/or a nozzle, and `c` — the only one
/// that goes negative in the data (`-2..=3`) — plausibly a fine skew or a placement
/// speed/force tier. **They are not named, and no default is invented**; confirming
/// them requires the live traffic or firmware capture called for in `CLAUDE.md`. They
/// are carried verbatim so a later pass can interpret them without re-reading files.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct UnconfirmedPlaceColumns {
    /// Column 6. Candidate: head index (1..=8) or nozzle selection.
    pub a: i64,
    /// Column 7. Candidate: nozzle index or a secondary selector.
    pub b: i64,
    /// Column 8. Negative-capable (`-2..=3` observed). Candidate: skew correction or a
    /// speed/force tier.
    pub c: i64,
}

/// One component to place, parsed from a `贴放文件` row.
#[derive(Debug, Clone, PartialEq)]
pub struct ComponentTask {
    /// 1-based sequence index as written in the file.
    pub seq: i64,
    /// The footprint / package portion of column 1 (before the first `/`), e.g.
    /// `SOT-363-6_L2.0-W1.3-P0.65-LS2.1-BL` or `0201`.
    pub footprint: String,
    /// The part portion of column 1 (after the first `/`), e.g. `L2N7002DW1T1G` or
    /// `R4K7`. Empty if column 1 carried no `/`.
    pub part: String,
    /// Component centre X on the board, millimetres (relative to the board origin).
    pub x_mm: f64,
    /// Component centre Y on the board, millimetres.
    pub y_mm: f64,
    /// Placement rotation, degrees. `360` appears in the data as written; it is kept
    /// verbatim (not normalised to 0) so the plan is a faithful image of the file.
    pub rotation_deg: f64,
    /// Feeder number this component is picked from. Resolved against the feeder table
    /// by [`crate::job::JobPlan::parse`].
    pub feeder: i64,
    /// The three columns whose meaning is not yet confirmed. See
    /// [`UnconfirmedPlaceColumns`].
    pub unconfirmed: UnconfirmedPlaceColumns,
    /// Whether this placement is enabled (column 15). A disabled row is retained, not
    /// dropped, so the plan can report it.
    pub enabled: bool,
    /// Reference designator (column 16), e.g. `U4`. May be empty in a malformed row.
    pub refdes: String,
}

impl ComponentTask {
    /// Parse one placement row. `line` is the file line number for error reporting.
    ///
    /// # Errors
    /// [`FieldError`] naming the column if a required numeric field is missing or
    /// malformed. `seq`, `x`, `y`, `rotation`, and `feeder` are required; a row missing
    /// any of them is a corrupt program, not a skippable blank.
    pub fn parse_row(line: usize, record: &str) -> Result<Self, FieldError> {
        let f = Fields::split(line, record);
        let (footprint, part) = split_package_part(f.text_opt(1).unwrap_or(""));
        Ok(ComponentTask {
            seq: f.i64(0)?,
            footprint,
            part,
            x_mm: f.f64(2)?,
            y_mm: f.f64(3)?,
            rotation_deg: f.f64(4)?,
            feeder: f.i64(5)?,
            unconfirmed: UnconfirmedPlaceColumns {
                a: f.i64_opt(6)?.unwrap_or(0),
                b: f.i64_opt(7)?.unwrap_or(0),
                c: f.i64_opt(8)?.unwrap_or(0),
            },
            // An absent enabled flag is treated as disabled: a program row that does not
            // clearly say "place me" is not placed. This is the safe reading.
            enabled: f.bool_opt(15).unwrap_or(false),
            refdes: f.text_opt(16).unwrap_or("").to_owned(),
        })
    }
}

/// Split a `package/part` string on its first `/`. A string with no `/` is all
/// footprint and an empty part.
fn split_package_part(raw: &str) -> (String, String) {
    match raw.split_once('/') {
        Some((pkg, part)) => (pkg.to_owned(), part.to_owned()),
        None => (raw.to_owned(), String::new()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_a_real_placement_row() {
        let t = ComponentTask::parse_row(
            2,
            "1,SOT-363-6_L2.0-W1.3-P0.65-LS2.1-BL/L2N7002DW1T1G,-1.24,-1.46,90,27,4,2,3,\
             运行,试贴,读取,删除,上移,下移,True,U4,",
        )
        .expect("parses");
        assert_eq!(t.seq, 1);
        assert_eq!(t.footprint, "SOT-363-6_L2.0-W1.3-P0.65-LS2.1-BL");
        assert_eq!(t.part, "L2N7002DW1T1G");
        assert_eq!(t.x_mm, -1.24);
        assert_eq!(t.y_mm, -1.46);
        assert_eq!(t.rotation_deg, 90.0);
        assert_eq!(t.feeder, 27);
        assert_eq!(t.unconfirmed, UnconfirmedPlaceColumns { a: 4, b: 2, c: 3 });
        assert!(t.enabled);
        assert_eq!(t.refdes, "U4");
    }

    #[test]
    fn negative_unconfirmed_column_is_preserved() {
        // Row 2 in the real file has c = -2; it must not be clamped or dropped.
        let t = ComponentTask::parse_row(
            3,
            "2,SOT-23-3_L2.9/LR6232A18M(LRC),7.26,-1.94,90,28,3,2,-2,\
             运行,试贴,读取,删除,上移,下移,True,U3,",
        )
        .expect("parses");
        assert_eq!(t.unconfirmed.c, -2);
        assert_eq!(t.rotation_deg, 90.0);
    }

    #[test]
    fn a_disabled_row_is_kept() {
        let t = ComponentTask::parse_row(
            5,
            "4,0201/R4K7,2.65,-2.78,180,16,1,7,3,运行,试贴,读取,删除,上移,下移,False,R6,",
        )
        .expect("parses");
        assert!(!t.enabled);
        assert_eq!(t.refdes, "R6");
        assert_eq!(t.footprint, "0201");
        assert_eq!(t.part, "R4K7");
    }

    #[test]
    fn a_row_missing_a_required_coordinate_is_an_error() {
        let e = ComponentTask::parse_row(9, "9,0201/R2K,,3.92,270,19,2,3,1,x,x,x,x,x,x,False,R1,");
        assert!(e.is_err(), "an empty X is a corrupt program row, not a blank to skip");
    }
}
