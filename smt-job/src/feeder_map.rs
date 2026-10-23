//! The feeder table embedded in the job file (`飞达坐标数据` section).
//!
//! This section has the **same row layout as `fdsj.txt`**, which
//! [`smt_migration::feeder::FeederSlot`] already documents; the columns are mirrored
//! here rather than reached across because in the job file this table is a *snapshot*
//! whose job is to resolve the feeder numbers named by the placement list. A row with
//! coordinates but no part is a real, positioned-but-empty slot and is kept; only a row
//! with no coordinate at all is skipped.
//!
//! ```text
//! 16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,
//! │  │         │    │       │       │ │   │                                  └ 14 飞达规格 (pitch)
//! │  │         │    │       │       │ │   └ 7 间隔时间 interval, ms
//! │  │         │    │       │       │ └ 6 取料高度 pick height, old Z frame
//! │  │         │    │       │       └ 5 角度补偿 angle compensation, degrees
//! │  │         │    │       └ Y, legacy frame
//! │  │         │    └ X, legacy frame
//! │  │         └ package
//! │  └ package/part
//! └ index
//! ```
//!
//! The names are the vendor feeder grid's headers (`docs/VENDOR-APP-FEATURES.md` §2.3).
//! Columns 5 and 6 were once read as a Z offset and a pick angle, which handed the
//! planner a Z height to turn the nozzle by.
//!
//! ⚠ X, Y and the pick height are in the vendor's frames, not the live one: X/Y in the
//! legacy negative frame at 100 pulses/mm, like every coordinate in the job file, and the
//! height in the old Z frame. No conversion to this host's frames has been measured. A
//! pick sequence or plan built from these numbers is in the legacy frame too and is never
//! to be commanded unconverted, and the height is never a live depth. Nothing here is a
//! safety function, and the standing residuals are unchanged: a single-channel E-stop
//! that needs a person; no external device monitoring; no guard interlock; no
//! controller- or drive-enforced travel limit (the soft limits live only in the host);
//! racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing, so a Z
//! height is a belief; no software stop is proven to reach the head board's Z lifts.

use std::collections::BTreeMap;

use smt_migration::record::{FieldError, Fields};
use smt_migration::section::Section;

/// One feeder slot's assignment and pick geometry.
#[derive(Debug, Clone, PartialEq)]
pub struct FeederAssignment {
    /// 1-based feeder number as written.
    pub index: i64,
    /// The part loaded in this feeder, or `None` for a positioned-but-empty slot.
    /// Taken from the part portion of column 1 (after the first `/`).
    pub part: Option<String>,
    /// The package/footprint of the loaded part (column 1 before `/`, or column 2),
    /// e.g. `0201`. `None` for an empty slot.
    pub package: Option<String>,
    /// Pick X, millimetres in the legacy negative frame. Never to be commanded
    /// unconverted.
    pub x_mm: f64,
    /// Pick Y, millimetres in the legacy negative frame. Never to be commanded
    /// unconverted.
    pub y_mm: f64,
    /// Column 5, 角度补偿: the lane's angle compensation, degrees, signed. `0` on every
    /// lane of the real job file. The planner turns the nozzle to it before the pick;
    /// which way a positive value turns the nozzle on this machine is unmeasured, so a
    /// non-zero one leaves the plan not production-ready, and an empty one skips the
    /// lane's placements.
    pub angle_comp_deg: Option<f64>,
    /// Column 6, 取料高度: the height the vendor software picked at, millimetres in its
    /// own Z frame (`-20` to `-27` in the real job file). ⚠ Never a live depth.
    pub pick_height_legacy_mm: Option<f64>,
    /// Column 7, 间隔时间: milliseconds the vendor sleeps between the frames of this
    /// lane's advance (`docs/udp-protocol.md` §10.21-§10.22).
    pub interval_ms: Option<f64>,
    /// Column 14, 飞达规格: the feeder pitch, millimetres (`4` on 78 of the real job
    /// file's 80 lanes, `12` and `16` on the others). Carried verbatim; nothing uses it
    /// yet.
    pub feeder_pitch_mm: Option<i64>,
}

impl FeederAssignment {
    /// `true` when this slot carries any part or package label, i.e. a component is
    /// loaded. A slot may name only an (abbreviated) package with no `/part` suffix —
    /// feeder 27 in the real file is just `SOT-363` — and that is still loaded. Only a
    /// positioned-but-unlabelled slot (columns 1 and 2 both empty) is unloaded.
    #[must_use]
    pub fn is_loaded(&self) -> bool {
        self.part.is_some() || self.package.is_some()
    }
}

/// The feeder table: every slot, in file order, with lookup by feeder number.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct FeederTable {
    slots: Vec<FeederAssignment>,
    by_index: BTreeMap<i64, usize>,
}

impl FeederTable {
    /// Parse the feeder-table section. Rows without an X coordinate (fully-empty slot
    /// lines) are skipped.
    ///
    /// # Errors
    /// [`FieldError`] naming the line if a present coordinate column is malformed.
    pub fn parse_section(section: &Section<'_>) -> Result<Self, FieldError> {
        let mut table = FeederTable::default();
        for (line, record) in section.rows() {
            let f = Fields::split(*line, record);
            let Some(x_mm) = f.f64_opt(3)? else {
                continue; // fully-empty slot line
            };
            // Column 1 is `package/part`; column 2 repeats the package. Prefer the
            // split of column 1, falling back to column 2 for the package.
            let (package, part) = match f.text_opt(1) {
                Some(raw) => match raw.split_once('/') {
                    Some((pkg, part)) => (Some(pkg.to_owned()), Some(part.to_owned())),
                    None => (Some(raw.to_owned()), None),
                },
                None => (f.text_opt(2).map(str::to_owned), None),
            };
            let assignment = FeederAssignment {
                index: f.i64(0)?,
                part,
                package,
                x_mm,
                y_mm: f.f64(4)?,
                angle_comp_deg: f.f64_opt(5)?,
                pick_height_legacy_mm: f.f64_opt(6)?,
                interval_ms: f.f64_opt(7)?,
                feeder_pitch_mm: f.i64_opt(14)?,
            };
            let pos = table.slots.len();
            table.by_index.insert(assignment.index, pos);
            table.slots.push(assignment);
        }
        Ok(table)
    }

    /// Look up a feeder by its number.
    #[must_use]
    pub fn get(&self, index: i64) -> Option<&FeederAssignment> {
        self.by_index.get(&index).and_then(|&pos| self.slots.get(pos))
    }

    /// Every slot, in file order.
    #[must_use]
    pub fn slots(&self) -> &[FeederAssignment] {
        &self.slots
    }

    /// The number of loaded (part-assigned) slots.
    #[must_use]
    pub fn loaded_count(&self) -> usize {
        self.slots.iter().filter(|s| s.is_loaded()).count()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_migration::section::SectionedFile;

    fn section(text: &str) -> smt_migration::section::Section<'_> {
        SectionedFile::parse(text).sections().first().cloned().expect("one section")
    }

    const SAMPLE: &str = "===***飞达坐标数据***===\r\n\
        14,,,-365.88,-403.18,0,-20,50,False,False,运行,打开,校正,模板,4,\r\n\
        16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        65,,,,,,,,,,运行,打开,校正,模板,,\r\n";

    #[test]
    fn parses_loaded_and_empty_positioned_slots() {
        let table = FeederTable::parse_section(&section(SAMPLE)).expect("parses");
        // Slot 14 is positioned but empty; slot 16 is loaded; slot 65 is fully empty and skipped.
        assert_eq!(table.slots().len(), 2);
        assert_eq!(table.loaded_count(), 1);

        let empty = table.get(14).expect("slot 14 present");
        assert!(!empty.is_loaded());
        assert_eq!(empty.x_mm, -365.88);

        let loaded = table.get(16).expect("slot 16 present");
        assert_eq!(loaded.part.as_deref(), Some("R4K7"));
        assert_eq!(loaded.package.as_deref(), Some("0201"));
        assert_eq!(loaded.x_mm, -334.89);
        assert_eq!(loaded.angle_comp_deg, Some(0.0), "column 5 is 角度补偿");
        assert_eq!(loaded.pick_height_legacy_mm, Some(-25.0), "column 6 is 取料高度");
        assert_eq!(loaded.interval_ms, Some(50.0), "column 7 is 间隔时间");
        assert_eq!(loaded.feeder_pitch_mm, Some(4), "column 14 is 飞达规格");
    }

    #[test]
    fn an_empty_cell_is_none_never_zero() {
        let text = "===***飞达坐标数据***===\r\n\
            14,,,-365.88,-403.18,,,,False,False,运行,打开,校正,模板,,\r\n";
        let table = FeederTable::parse_section(&section(text)).expect("parses");
        let slot = table.get(14).expect("slot 14 present");
        assert_eq!(slot.angle_comp_deg, None);
        assert_eq!(slot.pick_height_legacy_mm, None);
        assert_eq!(slot.interval_ms, None);
        assert_eq!(slot.feeder_pitch_mm, None);
    }

    #[test]
    fn missing_feeder_number_is_none() {
        let table = FeederTable::parse_section(&section(SAMPLE)).expect("parses");
        assert!(table.get(99).is_none());
    }
}
