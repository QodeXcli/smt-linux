//! The placement list: one [`ComponentTask`] per row of the `贴放文件` section.
//!
//! ## Row layout (17 data columns, from the real files)
//!
//! ```text
//! 1,SOT-363-6_.../L2N7002DW1T1G,-1.24,-1.46,90,27,4,2,3,运行,试贴,读取,删除,上移,下移,True,U4,
//! │ └ package/part ───────────┘ └x─┘ └y──┘ │  │  │ │ │ └────── UI button labels ─────┘ │    └ refdes
//! seq                                       θ  fdr └──┬──┘  (constant, not data)   不贴片
//! ```
//!
//! | Col | Header in the vendor UI | Meaning | Confidence |
//! |-----|---|---------|------------|
//! | 0 | 行数 | sequence index (1-based) | confirmed |
//! | 1 | 元件名 | `package/part` (split on first `/`) | confirmed |
//! | 2,3 | X轴 / Y轴 | component X,Y on the board, mm | confirmed |
//! | 4 | 角度 | rotation, degrees (0/90/180/270/360) | confirmed |
//! | 5 | 飞达号 | feeder number → resolves in the feeder table | confirmed (cross-checked) |
//! | 6 | 吸嘴号 | nozzle / head number (1..=8) | **decoded from the vendor UI** |
//! | 7 | 分组 | pick-batch group | **decoded from the vendor UI** |
//! | 8 | 角度补偿 | angle compensation, degrees (signed) | **decoded from the vendor UI** |
//! | 9..14 | 运行 试贴 读取 删除 上移 下移 | UI button labels | constant, not data |
//! | 15 | **不贴片** | **do NOT place** (`True` = skip) | **decoded from the vendor UI** |
//! | 16 | 位号 | reference designator (`U4`, `R6`, `C1`) | confirmed |
//!
//! # ⚠ Column 15 is a *skip* flag, and was read backwards
//!
//! The vendor application heads this column **不贴片** — "do not place" — and renders it
//! as a checkbox that is **ticked** exactly on the rows whose file value is `True`
//! (`docs/VENDOR-APP-FEATURES.md` §2.1, checked row by row against this crate's own
//! fixture). This crate previously called the column `enabled` and read `True` as "place
//! me", which is the precise inverse: it would have placed the parts the operator
//! excluded and skipped the ones they wanted. The field is now named after the column.

use smt_migration::record::{FieldError, Fields};

/// Placement columns 6, 7 and 8, as the vendor application labels them.
///
/// These were carried as three unnamed integers until the vendor UI was photographed:
/// its placement grid heads them 吸嘴号 / 分组 / 角度补偿
/// (`docs/VENDOR-APP-FEATURES.md` §2.2). They are still parsed verbatim — nothing here
/// validates a head number against the fitted nozzles or normalises the angle — but they
/// are no longer anonymous.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PlaceColumns {
    /// 吸嘴号 — the nozzle / head this row is placed with, 1..=8 on this machine.
    ///
    /// Not range-checked here: a job written for a 12-head machine is still a faithful
    /// file, and the planner is where a head that is not fitted becomes a defect.
    pub nozzle: i64,
    /// 分组 — the pick batch this placement belongs to. Rows sharing a group are picked
    /// together on different nozzles before the gantry travels to the board.
    ///
    /// ⚠ `smt_job::fetch` does not plan on this yet: it deliberately emits one
    /// pick-place per step and says so. This column is the data a multi-pickup planner
    /// needs.
    ///
    /// Confirmed a second time on 2026-09-13, from the vendor's IL rather than from the
    /// photograph this reading came from: its placement cycle counts the run of
    /// consecutive rows sharing this value, clamps the count to **twelve** — the head
    /// count — and sends it to the gantry board as `12<n>` when the feeder is electric
    /// (`docs/udp-protocol.md` §10.23). So the batching is an input carried in this
    /// column, not something a planner computes, and twelve is the machine's limit rather
    /// than a tuning choice.
    pub group: i64,
    /// 角度补偿 — angle compensation in degrees, signed (`-2..=3` observed). Added to
    /// [`ComponentTask::rotation_deg`] by whoever commands the R axis; not folded in
    /// here, so the file stays readable as written.
    pub angle_compensation_deg: i64,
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
    /// Columns 6, 7 and 8: nozzle, group, angle compensation. See [`PlaceColumns`].
    pub columns: PlaceColumns,
    /// 不贴片 (column 15): `true` means **do not place this row**. A skipped row is
    /// retained, not dropped, so the plan can report it. Use [`ComponentTask::enabled`]
    /// to ask the positive question.
    pub do_not_place: bool,
    /// Reference designator (column 16), e.g. `U4`. May be empty in a malformed row.
    pub refdes: String,
}

impl ComponentTask {
    /// Whether this row is placed — the inverse of [`ComponentTask::do_not_place`].
    #[must_use]
    pub const fn enabled(&self) -> bool {
        !self.do_not_place
    }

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
            columns: PlaceColumns {
                nozzle: f.i64_opt(6)?.unwrap_or(0),
                group: f.i64_opt(7)?.unwrap_or(0),
                angle_compensation_deg: f.i64_opt(8)?.unwrap_or(0),
            },
            // ⚠ An absent flag is treated as **do not place**: a row that does not
            // clearly say it should be placed is not placed. Same safe reading as
            // before, now on the correctly-oriented column.
            do_not_place: f.bool_opt(15).unwrap_or(true),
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
        assert_eq!(t.columns, PlaceColumns { nozzle: 4, group: 2, angle_compensation_deg: 3 });
        // ⚠ `True` in column 15 is 不贴片 — this row is SKIPPED. The vendor UI shows
        // U4's checkbox ticked (`docs/VENDOR-APP-FEATURES.md` §2.1).
        assert!(t.do_not_place);
        assert!(!t.enabled());
        assert_eq!(t.refdes, "U4");
    }

    #[test]
    fn negative_angle_compensation_is_preserved() {
        // Row 2 in the real file compensates by -2 degrees; it must not be clamped,
        // dropped, or folded into the rotation.
        let t = ComponentTask::parse_row(
            3,
            "2,SOT-23-3_L2.9/LR6232A18M(LRC),7.26,-1.94,90,28,3,2,-2,\
             运行,试贴,读取,删除,上移,下移,True,U3,",
        )
        .expect("parses");
        assert_eq!(t.columns.angle_compensation_deg, -2);
        assert_eq!(t.columns.nozzle, 3);
        assert_eq!(t.rotation_deg, 90.0, "compensation is not folded into the rotation");
    }

    #[test]
    fn a_placed_row_is_the_one_marked_false() {
        let t = ComponentTask::parse_row(
            5,
            "4,0201/R4K7,2.65,-2.78,180,16,1,7,3,运行,试贴,读取,删除,上移,下移,False,R6,",
        )
        .expect("parses");
        // `False` = 不贴片 clear = this row IS placed.
        assert!(!t.do_not_place);
        assert!(t.enabled());
        assert_eq!(t.refdes, "R6");
        assert_eq!(t.footprint, "0201");
        assert_eq!(t.part, "R4K7");
    }

    #[test]
    fn a_row_with_no_skip_flag_is_not_placed() {
        // The safe reading of a malformed row: if it does not clearly say it should be
        // placed, it is not placed.
        let t = ComponentTask::parse_row(6, "5,0201/R4K7,-1.67,0.90,180,16,1,3,0,")
            .expect("parses the columns it has");
        assert!(t.do_not_place);
        assert!(!t.enabled());
    }

    #[test]
    fn a_row_missing_a_required_coordinate_is_an_error() {
        let e = ComponentTask::parse_row(9, "9,0201/R2K,,3.92,270,19,2,3,1,x,x,x,x,x,x,False,R1,");
        assert!(e.is_err(), "an empty X is a corrupt program row, not a blank to skip");
    }
}
