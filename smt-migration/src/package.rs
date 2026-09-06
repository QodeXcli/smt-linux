//! `fzku.txt` — the footprint / package library (`封装库`).
//!
//! One row per package type. The real file has 290 rows, of which about 40 are
//! configured and the rest are empty template placeholders (skipped here):
//!
//! ```text
//! 0603,503,0.3,False,2000,2000,200,100,500,500,5,50,
//! TQFP32,507,0.5,False,2000,1000,100,100,1000,1000,1,50,
//!   │     │   │    │     └──────────────── speeds and per-package tuning ────────────┘
//!   │     │   │    └ vacuum check
//!   │     │   └ pick delay, seconds
//!   │     └ nozzle number
//!   └ package name
//! ```
//!
//! # A gap the report guessed at, now confirmed
//!
//! The report labelled column 2 *"Head Speed"* and the migration plan flagged that its
//! values (503, 505, 507) looked far more like nozzle numbers than speeds. The real
//! library confirms it: the values are exactly the nozzle numbers from `xzsj.txt`
//! (501/502/503/505/507). Column 2 selects the **nozzle** for the package, not a speed.
//! Reading it as a speed, as the report's label invited, would have driven the head at a
//! nonsensical rate.

use crate::record::{FieldError, Fields};
use crate::section::SectionedFile;

/// One package's placement parameters.
#[derive(Debug, Clone, PartialEq)]
pub struct PackageDef {
    /// Package name, e.g. `"0603"`, `"TQFP32"`.
    pub name: String,
    /// The nozzle number to use for this package (column 2 — a nozzle, not a speed).
    pub nozzle: Option<u16>,
    /// Pick delay before the part is considered seated, seconds.
    pub pick_delay_s: f64,
    /// Whether the vacuum interlock is checked for this package.
    pub vacuum_check: bool,
    /// The remaining tuning columns (speeds and limits), kept as raw values because
    /// their individual meanings are not documented and guessing them would be the same
    /// mistake the "Head Speed" mislabel already caused once.
    pub raw_tail: Vec<f64>,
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
/// [`FieldError`] if a configured row's pick delay is malformed. Rows with an empty
/// package name are template placeholders and are skipped.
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
        let mut raw_tail = Vec::new();
        let mut col = 4;
        while let Some(v) = f.f64_opt(col)? {
            raw_tail.push(v);
            col += 1;
        }
        packages.push(PackageDef {
            name: name.to_owned(),
            nozzle: f.text_opt(1).and_then(|s| s.parse::<u16>().ok()),
            pick_delay_s: f.f64_opt(2)?.unwrap_or(0.0),
            vacuum_check: f.bool_opt(3).unwrap_or(false),
            raw_tail,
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
    fn vacuum_check_and_pick_delay_are_read() {
        let f = parse(SAMPLE).expect("parses");
        let ic = f.get("TQFP32").expect("present");
        assert!(ic.vacuum_check, "the IC package checks vacuum");
        assert_eq!(ic.pick_delay_s, 0.5);
        let chip = f.get("0603").expect("present");
        assert!(!chip.vacuum_check, "the chip package historically did not");
    }

    #[test]
    fn empty_template_rows_are_skipped() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.packages.len(), 2, "the trailing blank row is not a package");
    }
}
