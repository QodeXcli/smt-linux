//! `fdsj.txt` — feeder coordinate data (`飞达坐标数据`).
//!
//! Ground truth from the real file, which corrects the reverse-engineering report:
//! there are **80 feeder positions** on this machine (the report said 12), arranged in
//! two banks — a front bank at Y ≈ -405 and a rear bank at Y ≈ +60. Each row:
//!
//! ```text
//! 10,C0201/0.1uf,C0201,-436.15,-402.73,0,-25,50,False,False,运行,打开,校正,模板,4,
//!  │      │        │       │       │    │  │   │              │    │    │    │   └ group / component count
//!  │      │        │       │       │    │  │   └ pitch        └ status words (run/open/calibrate/template)
//!  │      │        │       │       │    │  └ legacy pick depth Z, mm (-15..-27;
//!  │      │        │       │       │    │     vendor 取料高度 — see below)
//!  │      │        │       │       │    └ pick angle, degrees (vendor 角度补偿;
//!  │      │        │       │       │       uniformly 0 in the real data)
//!  │      │        │       │       └ Y
//!  │      │        │       └ X
//!  │      │        └ package
//!  │      └ part name
//!  └ 1-based slot index
//! ```
//!
//! ⚠ **Columns 5 and 6 were parsed swapped until 2026-11-30** (column 5 was
//! read as Z and column 6 as the angle). `docs/head-geometry.md` records the
//! layout as `id, name, footprint, X, Y, angle, Zdepth, …`, and the real data
//! agrees: column 5 is uniformly `0` across all 64 configured rows while
//! column 6 is `-15` (57 rows), `-27` (5), `-25` (1), `-16` (1). A pick angle
//! of `-25°` on a feeder tape is physically absurd; a pick depth of
//! `-15..-27 mm` matches the 15 mm head stroke and the `xzsj.txt` place
//! heights (`-24.0..-25.0 mm`). The contract's own gap record
//! (`smt-contract/src/migration.rs`, field `fdsj.txt:slot.pick_angle`)
//! already knew this reading — column 5 headed 角度补偿 (angle compensation,
//! signed, normally zero), column 6 the 取料高度 pick-height column.
//!
//! The definitive check — the column names in the vendor software's
//! `dataGridViewfd` grid — can only be done by the owner on the host (the
//! vendor app is not in this repo). If it ever contradicts this reading, the
//! parse reverts; see `docs/SAFETY-RESIDUALS.md` 2026-11-30.

use crate::record::{FieldError, Fields};
use crate::section::SectionedFile;

/// One feeder slot's tuned configuration.
#[derive(Debug, Clone, PartialEq)]
pub struct FeederSlot {
    /// 1-based slot index as written in the file.
    pub index: i64,
    /// Part name, if the slot is assigned one (e.g. `"C0201/0.1uf"`).
    pub name: Option<String>,
    /// Package, if named (e.g. `"C0201"`).
    pub package: Option<String>,
    /// Pick X, millimetres.
    pub x_mm: f64,
    /// Pick Y, millimetres.
    pub y_mm: f64,
    /// Legacy pick depth Z, millimetres (column 6, vendor 取料高度). `-15` in
    /// most rows, `-27`/`-25`/`-16` in a few — consistent with the 15 mm head
    /// stroke and the `xzsj.txt` place heights.
    ///
    /// ⚠ **Unvalidated legacy data.** The head board (`:2000`) takes Z
    /// commands in motor steps (`00<steps><A..N>`), and the Z mm-to-steps
    /// factor (claimed `100 pulses/mm`) has **not** been ruler-verified on
    /// the machine. This mm value must **never** drive motion directly; it is
    /// a seed for the pick-depth teach only (see `smt-calibration`).
    pub legacy_pick_z_mm: f64,
    /// Pick angle, degrees (column 5, vendor 角度补偿 — an angle compensation,
    /// signed, normally zero). Uniformly `0` in the real data.
    pub pick_angle_deg: f64,
    /// Tape pitch, in the file's own units (see the migration plan's open question).
    pub pitch: f64,
    /// The trailing group / component-count value, when present.
    pub group: Option<i64>,
}

/// Feeder data plus anything the parser could not place.
#[derive(Debug, Clone, PartialEq)]
pub struct FeederFile {
    /// Every parsed slot, in file order.
    pub slots: Vec<FeederSlot>,
    /// The `===***其他数据***===` (other data) trailer values, kept verbatim. In the
    /// real file this is `110,100`; its meaning is undocumented, so it is not
    /// interpreted, only preserved.
    pub other_data: Vec<String>,
}

/// Parse `fdsj.txt` from already-decoded text.
///
/// # Errors
/// [`FieldError`] naming the offending line if a coordinate column is malformed. Rows
/// whose numeric columns are simply empty (an unconfigured slot) are skipped, not
/// errored — an empty slot is normal.
pub fn parse(text: &str) -> Result<FeederFile, FieldError> {
    let file = SectionedFile::parse(text);
    let mut slots = Vec::new();
    let mut other_data = Vec::new();

    for section in file.sections() {
        let is_other = section.header.map(|h| h.contains("其他")).unwrap_or(false);
        for (line, record) in section.rows() {
            let f = Fields::split(*line, record);
            if is_other {
                other_data.push((*record).to_owned());
                continue;
            }
            // A row with no X coordinate is an empty slot line; skip it rather than
            // failing the whole file.
            let Some(x_mm) = f.f64_opt(3)? else {
                continue;
            };
            slots.push(FeederSlot {
                index: f.i64(0)?,
                name: f.text_opt(1).map(str::to_owned),
                package: f.text_opt(2).map(str::to_owned),
                x_mm,
                y_mm: f.f64(4)?,
                legacy_pick_z_mm: f.f64_opt(6)?.unwrap_or(0.0),
                pick_angle_deg: f.f64_opt(5)?.unwrap_or(0.0),
                pitch: f.f64_opt(7)?.unwrap_or(0.0),
                group: f.i64_opt(14)?,
            });
        }
    }
    Ok(FeederFile { slots, other_data })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "===***飞达坐标数据***===\r\n\
        1,,,-534.04,-405.19,0,-15,50,False,False,运行,打开,校正,模板,12,\r\n\
        10,C0201/0.1uf,C0201,-436.15,-402.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        65,,,,,,,,,,运行,打开,校正,模板,,\r\n\
        ===***其他数据***===\r\n\
        110,100\r\n";

    #[test]
    fn parses_named_and_unnamed_slots() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.slots.len(), 2, "the empty slot 65 is skipped");
        let s1 = &f.slots[0];
        assert_eq!(s1.index, 1);
        assert_eq!(s1.name, None);
        assert_eq!(s1.x_mm, -534.04);
        // Column 5 is the pick angle (uniformly 0); column 6 is the legacy
        // pick depth Z. The old parse had them backwards.
        assert_eq!(s1.pick_angle_deg, 0.0);
        assert_eq!(s1.legacy_pick_z_mm, -15.0);

        let s10 = &f.slots[1];
        assert_eq!(s10.name.as_deref(), Some("C0201/0.1uf"));
        assert_eq!(s10.package.as_deref(), Some("C0201"));
        assert_eq!(s10.pick_angle_deg, 0.0);
        assert_eq!(s10.legacy_pick_z_mm, -25.0);
        assert_eq!(s10.group, Some(4));
    }

    #[test]
    fn the_other_data_trailer_is_preserved_not_interpreted() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.other_data, vec!["110,100".to_string()]);
    }
}
