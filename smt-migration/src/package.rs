//! `fzku.txt` — the footprint / package library (`封装库`).
//!
//! One row per package type. The real file has 290 rows, of which about 40 are
//! configured and the rest are empty template placeholders (skipped here):
//!
//! ```text
//! 0603,503,0.3,False,2000,2000,200,100,500,500,5,50,
//! TQFP32,507,0.5,True,2000,1000,100,100,1000,1000,1,50,
//!   │     │   │    │    │    │   │   │   │   │  │  └ 相似度  match similarity, %
//!   │     │   │    │    │    │   │   │   │   │  └ 范围      search range
//!   │     │   │    │    │    │   │   │   └───┴ X尺寸 / Y尺寸  part size
//!   │     │   │    │    │    │   └───┴ 取料延时 / 放料延时  pick/place delay, ms
//!   │     │   │    │    └────┴ 贴片速度 / 取放速度  speeds, unit unstated
//!   │     │   │    └ 精校      fine-calibration pass for this package
//!   │     │   └ 厚度      part thickness, mm
//!   │     └ 吸嘴      nozzle number
//!   └ 元件封装  package name
//! ```
//!
//! # Two gaps the report guessed at, now read off the vendor UI
//!
//! **Column 2.** The report labelled it *"Head Speed"* and the migration plan flagged
//! that its values (503, 505, 507) looked far more like nozzle numbers than speeds. The
//! real library confirms it: they are exactly the nozzle numbers from `xzsj.txt`. Column 2
//! selects the **nozzle**, not a speed.
//!
//! **Columns 3 and 4.** This module previously read column 3 as a pick delay in seconds
//! and column 4 as a vacuum-check flag. The vendor's own `packaging` table
//! (`docs/VENDOR-APP-FEATURES.md` §2.7) names its columns
//! `元件封装 | 吸嘴 | 厚度 | 精校 | 贴片速度 | 取放速度 | 取料延时 | 放料延时 | …`, so
//! column 3 is **thickness in millimetres** and column 4 is **精校**, the per-package
//! fine-calibration pass. The delays are columns 7 and 8, in milliseconds, which is also
//! why a second delay in column 3 never made sense.
//!
//! The flag's values corroborate the reading: it is `False` for 0603, SOT-23 and SO-16
//! and `True` for TQFP32 and the LQFP100 — fine alignment on for fine-pitch ICs and off
//! for chips, which is exactly how a shop trades accuracy for cycle time. As a *vacuum*
//! check the same pattern would have said the machine deliberately stopped detecting
//! dropped chip parts, which is what the old gap entry concluded. It was reading the
//! wrong column.

use crate::record::{FieldError, Fields};
use crate::section::SectionedFile;

/// One package's placement parameters.
#[derive(Debug, Clone, PartialEq)]
pub struct PackageDef {
    /// Package name, e.g. `"0603"`, `"TQFP32"`.
    pub name: String,
    /// The nozzle number to use for this package (column 2 — a nozzle, not a speed).
    pub nozzle: Option<u16>,
    /// 厚度 — part thickness, millimetres. Column 3.
    pub thickness_mm: f64,
    /// 精校 — whether this package gets the flying-camera fine-alignment pass. Column 4.
    ///
    /// The per-package accuracy/speed trade: on for fine-pitch ICs, off for chips.
    pub fine_calibration: bool,
    /// 贴片速度 — placement speed. **Unit unstated**, so kept raw: steps/s, mm/min and a
    /// raw timer reload all remain plausible and differ by orders of magnitude.
    pub place_speed_raw: Option<f64>,
    /// 取放速度 — pick/place speed, same unit question.
    pub pick_place_speed_raw: Option<f64>,
    /// 取料延时 — pick delay, milliseconds.
    ///
    /// ⚠ **This column does not reach the placement cycle.** A lead recorded here for one
    /// day suggested it fed `yKK7qJYNjd[nozzle]`, the vendor's per-nozzle pause between
    /// opening a vacuum and moving Z. The array's writer was then found: it stores **zero**,
    /// at all 132 sites (`docs/udp-protocol.md` §10.35). `Thread.Sleep(0)` is a yield, not a
    /// wait, so the vendor puts **no delay at all** there and this value is not what it
    /// would have used.
    ///
    /// The column is still migrated, because it is in the machine's file and says something
    /// about the part. What it is *for* is not established, and it is no longer assumed to
    /// be cycle timing.
    pub pick_delay_ms: Option<f64>,
    /// 放料延时 — place delay, milliseconds.
    ///
    /// ⚠ Same story: the cycle's place pause is `PFE7MJ6ErV[nozzle]`, and it is also always
    /// zero. See [`PackageEntry::pick_delay_ms`].
    pub place_delay_ms: Option<f64>,
    /// X尺寸 — the part's X size as the vision search uses it. Unit unstated (the values
    /// are in the hundreds, so these are very likely hundredths of a millimetre, but
    /// "very likely" is not a migrated calibration).
    pub size_x_raw: Option<f64>,
    /// Y尺寸 — the part's Y size, same unit question.
    pub size_y_raw: Option<f64>,
    /// 范围 — vision search range. Unit unstated.
    pub search_range_raw: Option<f64>,
    /// 相似度 — the match similarity threshold this package needs, per cent.
    pub similarity_pct: Option<f64>,
}

/// The parsed package library.
#[derive(Debug, Clone, PartialEq)]
pub struct PackageFile {
    /// Configured packages, in file order. Empty template rows are omitted.
    pub packages: Vec<PackageDef>,
}

impl PackageFile {
    /// Look up a package by exact name.
    #[must_use]
    pub fn get(&self, name: &str) -> Option<&PackageDef> {
        self.packages.iter().find(|p| p.name == name)
    }

    /// Every distinct nozzle number the library references.
    #[must_use]
    pub fn referenced_nozzles(&self) -> Vec<u16> {
        let mut v: Vec<u16> = self.packages.iter().filter_map(|p| p.nozzle).collect();
        v.sort_unstable();
        v.dedup();
        v
    }
}

/// Parse `fzku.txt`.
///
/// # Errors
/// [`FieldError`] if a configured row's thickness or any numeric tuning column is
/// malformed. Rows with an empty package name are template placeholders and are skipped.
pub fn parse(text: &str) -> Result<PackageFile, FieldError> {
    let file = SectionedFile::parse(text);
    let mut packages = Vec::new();
    let Some(section) = file.primary() else {
        return Ok(PackageFile { packages });
    };
    for (line, record) in section.rows() {
        let f = Fields::split(*line, record);
        let Some(name) = f.text_opt(0) else {
            continue; // empty template row
        };
        packages.push(PackageDef {
            name: name.to_owned(),
            nozzle: f.text_opt(1).and_then(|s| s.parse::<u16>().ok()),
            thickness_mm: f.f64_opt(2)?.unwrap_or(0.0),
            fine_calibration: f.bool_opt(3).unwrap_or(false),
            place_speed_raw: f.f64_opt(4)?,
            pick_place_speed_raw: f.f64_opt(5)?,
            pick_delay_ms: f.f64_opt(6)?,
            place_delay_ms: f.f64_opt(7)?,
            size_x_raw: f.f64_opt(8)?,
            size_y_raw: f.f64_opt(9)?,
            search_range_raw: f.f64_opt(10)?,
            similarity_pct: f.f64_opt(11)?,
        });
    }
    Ok(PackageFile { packages })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "===***封装库***===\r\n\
        0603,503,0.3,False,2000,2000,200,100,500,500,5,50,\r\n\
        TQFP32,507,0.5,True,2000,1000,100,100,1000,1000,1,50,\r\n\
        ,,,,,,,,,,,,\r\n";

    #[test]
    fn column_two_is_the_nozzle_number_not_a_speed() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.get("0603").and_then(|p| p.nozzle), Some(503));
        assert_eq!(f.get("TQFP32").and_then(|p| p.nozzle), Some(507));
        assert_eq!(f.referenced_nozzles(), vec![503, 507]);
    }

    #[test]
    fn column_three_is_thickness_and_column_four_is_the_fine_calibration_flag() {
        let f = parse(SAMPLE).expect("parses");
        let ic = f.get("TQFP32").expect("present");
        assert_eq!(ic.thickness_mm, 0.5);
        assert!(ic.fine_calibration, "fine-pitch ICs get the flying-camera pass");
        let chip = f.get("0603").expect("present");
        assert_eq!(chip.thickness_mm, 0.3);
        assert!(!chip.fine_calibration, "chips skip it, trading accuracy for cycle time");
    }

    #[test]
    fn the_delays_are_the_millisecond_columns_not_the_thickness() {
        let f = parse(SAMPLE).expect("parses");
        let chip = f.get("0603").expect("present");
        assert_eq!(chip.pick_delay_ms, Some(200.0));
        assert_eq!(chip.place_delay_ms, Some(100.0));
        let ic = f.get("TQFP32").expect("present");
        assert_eq!(ic.pick_delay_ms, Some(100.0));
        assert_eq!(ic.place_delay_ms, Some(100.0));
    }

    #[test]
    fn the_vision_columns_are_named_and_the_speeds_stay_raw() {
        let f = parse(SAMPLE).expect("parses");
        let ic = f.get("TQFP32").expect("present");
        assert_eq!(ic.place_speed_raw, Some(2000.0));
        assert_eq!(ic.pick_place_speed_raw, Some(1000.0));
        assert_eq!((ic.size_x_raw, ic.size_y_raw), (Some(1000.0), Some(1000.0)));
        assert_eq!(ic.search_range_raw, Some(1.0));
        assert_eq!(ic.similarity_pct, Some(50.0));
    }

    #[test]
    fn a_short_row_leaves_the_tuning_columns_absent_rather_than_zero() {
        let f = parse("===***封装库***===\r\n0402,501,0.2,False,\r\n").expect("parses");
        let p = f.get("0402").expect("present");
        assert_eq!(p.thickness_mm, 0.2);
        assert_eq!(p.pick_delay_ms, None, "absent is not a zero-millisecond delay");
        assert_eq!(p.similarity_pct, None);
    }

    #[test]
    fn empty_template_rows_are_skipped() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.packages.len(), 2, "the trailing blank row is not a package");
    }
}
