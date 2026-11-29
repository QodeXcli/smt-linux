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
//! │  └part──┘   └pkg┘ └x────┘ └y────┘ θ Z  pitch                         └ col14
//! index                     angle depth
//! ```
//!
//! ⚠ **Columns 5 and 6 were parsed swapped until 2026-11-30**: column 5 is
//! the pick angle (vendor 角度补偿, uniformly `0` in the real data) and
//! column 6 is the legacy pick depth Z in millimetres (vendor 取料高度,
//! `-15..-27`), not the other way round. See
//! [`smt_migration::feeder`] and `docs/SAFETY-RESIDUALS.md` 2026-11-30. The
//! legacy Z is unvalidated data and must never drive motion directly — the
//! head board takes motor steps, and the Z mm-to-steps factor is not
//! ruler-verified.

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
    /// Pick X, machine millimetres.
    pub x_mm: f64,
    /// Pick Y, machine millimetres.
    pub y_mm: f64,
    /// Legacy pick depth Z, millimetres (column 6, vendor 取料高度). `-15`
    /// in most rows, `-27`/`-25`/`-16` in a few.
    ///
    /// ⚠ **Unvalidated legacy data** — see [`smt_migration::feeder`]. The
    /// head board (`:2000`) takes Z in motor steps, and the Z mm-to-steps
    /// factor is not ruler-verified, so this value must never drive motion
    /// directly; it is a seed for the pick-depth teach only.
    pub legacy_pick_z_mm: f64,
    /// Pick angle, degrees (column 5, vendor 角度补偿 — an angle
    /// compensation, signed, normally zero). Uniformly `0` in the real data.
    pub pick_angle_deg: f64,
    /// Tape pitch (column 7), in the file's own units — the migration plan's open
    /// question, carried verbatim.
    pub pitch: f64,
    /// The trailing column 14 value (`4`, `12`, …). Candidate: tape width or nozzle
    /// class. **Unconfirmed**, kept verbatim.
    pub trailing: Option<i64>,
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
                legacy_pick_z_mm: f.f64_opt(6)?.unwrap_or(0.0),
                pick_angle_deg: f.f64_opt(5)?.unwrap_or(0.0),
                pitch: f.f64_opt(7)?.unwrap_or(0.0),
                trailing: f.i64_opt(14)?,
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
        // Column 5 is the pick angle (0); column 6 is the legacy pick depth.
        assert_eq!(loaded.pick_angle_deg, 0.0);
        assert_eq!(loaded.legacy_pick_z_mm, -25.0);
        assert_eq!(loaded.trailing, Some(4));
    }

    #[test]
    fn missing_feeder_number_is_none() {
        let table = FeederTable::parse_section(&section(SAMPLE)).expect("parses");
        assert!(table.get(99).is_none());
    }
}
