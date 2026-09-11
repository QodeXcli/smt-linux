//! Importing a standard pick-and-place CSV — KiCad, Altium, or anything close.
//!
//! The vendor software imports `AD10` and CSV directly (`docs/VENDOR-APP-FEATURES.md`
//! §3.1) and the rewrite could read only the machine's own `lswj.txt`. That means every
//! new board has to be keyed in by hand on the legacy UI before this software can touch
//! it, which is both the slowest step in the workflow and the one where a digit gets
//! typed wrong.
//!
//! # Detection, not configuration
//!
//! There is no single pick-and-place CSV format. KiCad writes
//! `Ref,Val,Package,PosX,PosY,Rot,Side`; Altium writes
//! `Designator,Comment,Footprint,Mid X,Mid Y,Rotation,Layer`; every other tool writes a
//! third thing. So [`import`] matches column *headers* against the aliases each field is
//! known by, and **refuses a file whose required columns it cannot identify** rather than
//! guessing by position. A positional guess that is wrong swaps X and Y, and a board
//! placed with X and Y swapped is scrap.
//!
//! # Units are read, never assumed
//!
//! KiCad writes `PosX` in millimetres. Altium writes `Mid X` in whatever the project is
//! set to and puts the unit in the header: `Mid X (mm)`, `Mid X (mil)`. A file that names
//! no unit is refused with [`ImportError::UnitNotStated`] — a mil file read as
//! millimetres puts every part 25 times too far out, and there is no plausible default
//! that is safe to pick on the operator's behalf (Axiom A6).
//!
//! # Bottom-side parts are refused, not mirrored
//!
//! This machine places one side at a time and nothing in this crate knows the board
//! outline, which is what a mirror needs. A bottom-side row is therefore recorded as a
//! [`ImportWarning::BottomSide`] and **excluded from the placement list**. Silently
//! mirroring them about a guessed axis would place a whole side of the board wrong;
//! silently placing them unmirrored would do the same thing while looking fine in the
//! file.
//!
//! # ⚠ Safety
//!
//! An imported job is inert data, but it becomes gantry motion over a real board. Nothing
//! here validates that a coordinate is inside the machine's travel — that is
//! [`smt_planner::limits`]'s job — and nothing here stops anything: on this machine the
//! only automatic stop is a person's hand on the E-stop, single channel, no guard
//! interlock (`docs/SAFETY-RESIDUALS.md`).

use std::collections::BTreeMap;

/// One placement read from a CSV.
#[derive(Debug, Clone, PartialEq)]
pub struct ImportedPlacement {
    /// 1-based row number in the file, for error messages that point at something.
    pub row: usize,
    /// Reference designator.
    pub refdes: String,
    /// Value / comment, e.g. `"4K7"`.
    pub value: String,
    /// Footprint / package, e.g. `"0402"`.
    pub footprint: String,
    /// X in millimetres, converted from whatever the file stated.
    pub x_mm: f64,
    /// Y in millimetres.
    pub y_mm: f64,
    /// Rotation in degrees, normalised to `[0, 360)`.
    pub rotation_deg: f64,
}

/// Something the import noticed but did not treat as fatal.
#[derive(Debug, Clone, PartialEq)]
pub enum ImportWarning {
    /// The row is a bottom-side part and was excluded. See the module docs.
    BottomSide {
        /// File row.
        row: usize,
        /// Its designator.
        refdes: String,
    },
    /// The row had no usable coordinate and was excluded.
    MissingCoordinate {
        /// File row.
        row: usize,
        /// Its designator, if it had one.
        refdes: String,
    },
    /// Two rows share a designator. Both are kept — a panelised CSV legitimately repeats
    /// designators — but a single-board file with duplicates is usually a bad export.
    DuplicateDesignator {
        /// The designator.
        refdes: String,
        /// How many rows carry it.
        count: usize,
    },
}

/// Why a file could not be imported at all.
#[derive(Debug, Clone, PartialEq)]
pub enum ImportError {
    /// The file has no rows, or no header row.
    Empty,
    /// A required column could not be identified from the header.
    ///
    /// Names what was missing and what the header actually said, because "import failed"
    /// sends somebody back to the file with nothing to look for.
    ColumnNotFound {
        /// Which field: `"refdes"`, `"x"`, `"y"`, `"rotation"`.
        field: &'static str,
        /// The header names the file did have.
        header: Vec<String>,
    },
    /// The coordinate columns state no unit and none can be inferred.
    UnitNotStated {
        /// The X header as written.
        x_header: String,
    },
    /// A coordinate or rotation could not be parsed.
    BadNumber {
        /// File row.
        row: usize,
        /// Which column.
        field: &'static str,
        /// The text that would not parse.
        text: String,
    },
    /// Every row was excluded, so the import produced nothing to place.
    NothingToPlace,
}

/// The length unit a file's coordinates are in.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LengthUnit {
    /// Millimetres.
    Millimetre,
    /// Thousandths of an inch.
    Mil,
    /// Inches.
    Inch,
}

impl LengthUnit {
    /// Millimetres per unit.
    #[must_use]
    pub const fn to_mm(self) -> f64 {
        match self {
            LengthUnit::Millimetre => 1.0,
            LengthUnit::Mil => 0.0254,
            LengthUnit::Inch => 25.4,
        }
    }

    /// Read a unit out of a column header, e.g. `"Mid X (mil)"`.
    #[must_use]
    pub fn from_header(header: &str) -> Option<Self> {
        let lower = header.to_lowercase();
        // Checked longest-first: "mil" is a substring of nothing here, but "mm" is a
        // substring of plenty, so anchor each on its bracket or word boundary.
        if lower.contains("(mm)") || lower.contains(" mm") || lower.ends_with("_mm") {
            Some(LengthUnit::Millimetre)
        } else if lower.contains("(mil)") || lower.contains(" mil") {
            Some(LengthUnit::Mil)
        } else if lower.contains("(inch)") || lower.contains("(in)") {
            Some(LengthUnit::Inch)
        } else {
            None
        }
    }
}

/// What an import produced.
#[derive(Debug, Clone, PartialEq)]
pub struct Import {
    /// The placements, in file order.
    pub placements: Vec<ImportedPlacement>,
    /// Everything excluded or worth flagging. **Not** a log to discard: a caller that
    /// drops these silently has lost the fact that a third of the board is on the bottom.
    pub warnings: Vec<ImportWarning>,
    /// The unit the file stated, recorded so the evidence archive can say what was read.
    pub unit: LengthUnit,
}

impl Import {
    /// How many placements were imported.
    #[must_use]
    pub fn len(&self) -> usize {
        self.placements.len()
    }

    /// Whether nothing was imported.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.placements.is_empty()
    }

    /// How many rows were excluded because they are on the bottom of the board.
    #[must_use]
    pub fn bottom_side_count(&self) -> usize {
        self.warnings.iter().filter(|w| matches!(w, ImportWarning::BottomSide { .. })).count()
    }
}

/// Column aliases, longest and most specific first so `"mid x"` wins over `"x"`.
const REFDES_ALIASES: &[&str] = &["designator", "refdes", "reference", "ref", "part", "component"];
const VALUE_ALIASES: &[&str] = &["comment", "value", "val"];
const FOOTPRINT_ALIASES: &[&str] = &["footprint", "package", "pattern"];
const X_ALIASES: &[&str] =
    &["mid x", "center-x", "centerx", "center x", "posx", "pos x", "ref-x", "x"];
const Y_ALIASES: &[&str] =
    &["mid y", "center-y", "centery", "center y", "posy", "pos y", "ref-y", "y"];
const ROTATION_ALIASES: &[&str] = &["rotation", "rotate", "rot"];
const SIDE_ALIASES: &[&str] = &["layer", "side", "tb"];

/// Import a pick-and-place CSV.
///
/// `unit_hint` supplies the length unit for files whose header does not state one (a
/// KiCad export, say). It is a *hint*, not an override: a header that states a unit wins,
/// because the file knows better than the caller.
///
/// # Errors
///
/// An [`ImportError`] naming what could not be identified or parsed. A file missing a
/// required column, or stating no unit with no hint given, is refused outright — see the
/// module docs for why neither is guessed.
pub fn import(text: &str, unit_hint: Option<LengthUnit>) -> Result<Import, ImportError> {
    let mut lines =
        text.lines().filter(|l| !l.trim().is_empty() && !l.trim_start().starts_with('#'));
    let header_line = lines.next().ok_or(ImportError::Empty)?;
    let header: Vec<String> =
        split_csv(header_line).into_iter().map(|s| s.trim().to_owned()).collect();

    let index = |aliases: &[&str]| -> Option<usize> {
        // Aliases are tried in priority order, each one exactly and then by containment
        // before the next is considered. Doing all the exact matches first instead would
        // let a bare `X` column beat `Mid X (mm)`, because the latter only ever matches by
        // containment — and an export that carries both puts the real coordinate in the
        // specific column.
        for alias in aliases {
            let exact = header.iter().position(|h| h.to_lowercase().trim() == *alias);
            if exact.is_some() {
                return exact;
            }
            let contains = header.iter().position(|h| h.to_lowercase().contains(alias));
            if contains.is_some() {
                return contains;
            }
        }
        None
    };

    let missing =
        |field: &'static str| ImportError::ColumnNotFound { field, header: header.clone() };
    let i_refdes = index(REFDES_ALIASES).ok_or_else(|| missing("refdes"))?;
    let i_x = index(X_ALIASES).ok_or_else(|| missing("x"))?;
    let i_y = index(Y_ALIASES).ok_or_else(|| missing("y"))?;
    let i_rot = index(ROTATION_ALIASES).ok_or_else(|| missing("rotation"))?;
    let i_value = index(VALUE_ALIASES);
    let i_footprint = index(FOOTPRINT_ALIASES);
    let i_side = index(SIDE_ALIASES);

    let x_header = header.get(i_x).cloned().unwrap_or_default();
    let unit = LengthUnit::from_header(&x_header)
        .or(unit_hint)
        .ok_or(ImportError::UnitNotStated { x_header: x_header.clone() })?;
    let factor = unit.to_mm();

    let mut placements = Vec::new();
    let mut warnings = Vec::new();
    let mut seen: BTreeMap<String, usize> = BTreeMap::new();

    for (offset, line) in lines.enumerate() {
        let row = offset + 2; // 1-based, and the header is row 1.
        let cells = split_csv(line);
        let cell = |i: usize| cells.get(i).map(|s| s.trim()).unwrap_or("");
        let refdes = cell(i_refdes).to_owned();

        if let Some(side_i) = i_side {
            let side = cell(side_i).to_lowercase();
            if side.starts_with('b') || side.contains("bottom") {
                // ⚠ Excluded, not mirrored — see the module docs.
                warnings.push(ImportWarning::BottomSide { row, refdes });
                continue;
            }
        }

        let (x_text, y_text) = (cell(i_x), cell(i_y));
        if x_text.is_empty() || y_text.is_empty() {
            warnings.push(ImportWarning::MissingCoordinate { row, refdes });
            continue;
        }
        let x = parse_number(x_text, row, "x")?;
        let y = parse_number(y_text, row, "y")?;
        let rot_text = cell(i_rot);
        // An absent rotation is 0 — unlike a coordinate, that is the actual convention
        // every one of these exporters uses for an unrotated part.
        let rot = if rot_text.is_empty() { 0.0 } else { parse_number(rot_text, row, "rotation")? };

        *seen.entry(refdes.clone()).or_default() += 1;
        placements.push(ImportedPlacement {
            row,
            refdes,
            value: i_value.map(|i| cell(i).to_owned()).unwrap_or_default(),
            footprint: i_footprint.map(|i| cell(i).to_owned()).unwrap_or_default(),
            x_mm: x * factor,
            y_mm: y * factor,
            rotation_deg: rot.rem_euclid(360.0),
        });
    }

    for (refdes, count) in seen {
        if count > 1 {
            warnings.push(ImportWarning::DuplicateDesignator { refdes, count });
        }
    }

    if placements.is_empty() {
        return Err(ImportError::NothingToPlace);
    }
    Ok(Import { placements, warnings, unit })
}

/// Split one CSV line, honouring double quotes (a footprint field routinely contains a
/// comma) and doubled quotes as an escaped quote.
fn split_csv(line: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut current = String::new();
    let mut in_quotes = false;
    let mut chars = line.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '"' if in_quotes && chars.peek() == Some(&'"') => {
                current.push('"');
                chars.next();
            }
            '"' => in_quotes = !in_quotes,
            ',' if !in_quotes => out.push(std::mem::take(&mut current)),
            _ => current.push(c),
        }
    }
    out.push(current);
    out
}

fn parse_number(text: &str, row: usize, field: &'static str) -> Result<f64, ImportError> {
    // Strip a trailing unit somebody typed into the cell rather than the header.
    let cleaned: String = text
        .trim()
        .trim_end_matches(|c: char| c.is_ascii_alphabetic() || c.is_whitespace())
        .to_owned();
    cleaned.parse::<f64>().ok().filter(|v| v.is_finite()).ok_or_else(|| ImportError::BadNumber {
        row,
        field,
        text: text.to_owned(),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const KICAD: &str = "Ref,Val,Package,PosX,PosY,Rot,Side\n\
        R1,4K7,R_0402_1005Metric,10.5,-20.25,90,top\n\
        C2,100nF,C_0402_1005Metric,12.0,-20.25,0,top\n\
        U3,STM32F407,LQFP-100,50.0,-40.0,270,top\n";

    const ALTIUM: &str = "Designator,Comment,Footprint,Mid X (mil),Mid Y (mil),Rotation,Layer\n\
        R1,4K7,0402,1000,2000,0,TopLayer\n\
        R2,4K7,0402,2000,2000,180,BottomLayer\n";

    #[test]
    fn a_kicad_export_imports_with_a_unit_hint() {
        let i = import(KICAD, Some(LengthUnit::Millimetre)).expect("imports");
        assert_eq!(i.len(), 3);
        assert_eq!(i.unit, LengthUnit::Millimetre);
        let first = i.placements.first().expect("one");
        assert_eq!(first.refdes, "R1");
        assert_eq!(first.value, "4K7");
        assert_eq!(first.footprint, "R_0402_1005Metric");
        assert_eq!((first.x_mm, first.y_mm), (10.5, -20.25));
        assert_eq!(first.rotation_deg, 90.0);
        assert_eq!(first.row, 2, "row 1 is the header");
    }

    #[test]
    fn a_header_that_states_its_unit_beats_the_callers_hint() {
        // The caller says millimetres; the file says mil. The file knows better.
        let i = import(ALTIUM, Some(LengthUnit::Millimetre)).expect("imports");
        assert_eq!(i.unit, LengthUnit::Mil);
        let r1 = i.placements.first().expect("one");
        assert!((r1.x_mm - 25.4).abs() < 1e-9, "1000 mil is 25.4 mm, got {}", r1.x_mm);
    }

    #[test]
    fn a_file_that_states_no_unit_and_gets_no_hint_is_refused() {
        // ⚠ Read as millimetres, a mil file puts every part 25 times too far out.
        match import(KICAD, None) {
            Err(ImportError::UnitNotStated { x_header }) => assert_eq!(x_header, "PosX"),
            other => panic!("a unit must never be assumed: {other:?}"),
        }
    }

    #[test]
    fn bottom_side_parts_are_excluded_and_counted_not_mirrored() {
        let i = import(ALTIUM, None).expect("imports");
        assert_eq!(i.len(), 1, "only the top-side part is placeable");
        assert_eq!(i.bottom_side_count(), 1);
        assert!(i.warnings.iter().any(|w| matches!(
            w,
            ImportWarning::BottomSide { refdes, .. } if refdes == "R2"
        )));
    }

    #[test]
    fn a_missing_required_column_names_itself_and_what_the_header_did_say() {
        let text = "Ref,Val,PosX,Rot\nR1,4K7,1.0,0\n";
        match import(text, Some(LengthUnit::Millimetre)) {
            Err(ImportError::ColumnNotFound { field, header }) => {
                assert_eq!(field, "y");
                assert_eq!(header, vec!["Ref", "Val", "PosX", "Rot"]);
            }
            other => panic!("expected a named refusal, got {other:?}"),
        }
    }

    #[test]
    fn mid_x_wins_over_a_bare_x_column() {
        let text = "Designator,X,Mid X (mm),Mid Y (mm),Rotation\nR1,999,1.5,2.5,0\n";
        let i = import(text, None).expect("imports");
        let r1 = i.placements.first().expect("one");
        assert_eq!(r1.x_mm, 1.5, "the specific header must win over the generic one");
    }

    #[test]
    fn a_quoted_field_containing_a_comma_stays_one_field() {
        let text = "Ref,Val,Package,PosX (mm),PosY (mm),Rot\n\
            U1,\"MCU, 100-pin\",LQFP-100,1.0,2.0,0\n";
        let i = import(text, None).expect("imports");
        assert_eq!(i.placements.first().expect("one").value, "MCU, 100-pin");
        assert_eq!(i.placements.first().expect("one").footprint, "LQFP-100");
    }

    #[test]
    fn a_doubled_quote_is_an_escaped_quote() {
        let text = "Ref,Val,PosX (mm),PosY (mm),Rot\nR1,\"1\"\"2\",1.0,2.0,0\n";
        let i = import(text, None).expect("imports");
        assert_eq!(i.placements.first().expect("one").value, "1\"2");
    }

    #[test]
    fn rotation_is_normalised_and_an_absent_one_is_zero() {
        let text = "Ref,PosX (mm),PosY (mm),Rot\n\
            R1,1.0,1.0,-90\n\
            R2,2.0,2.0,450\n\
            R3,3.0,3.0,\n";
        let i = import(text, None).expect("imports");
        let rots: Vec<f64> = i.placements.iter().map(|p| p.rotation_deg).collect();
        assert_eq!(rots, vec![270.0, 90.0, 0.0]);
    }

    #[test]
    fn a_row_with_no_coordinate_is_excluded_and_flagged_not_placed_at_the_origin() {
        let text = "Ref,PosX (mm),PosY (mm),Rot\nR1,1.0,1.0,0\nR2,,,0\n";
        let i = import(text, None).expect("imports");
        assert_eq!(i.len(), 1);
        // ⚠ An absent coordinate is not (0, 0) — that is a real place on the board.
        assert!(i.warnings.iter().any(|w| matches!(
            w,
            ImportWarning::MissingCoordinate { refdes, .. } if refdes == "R2"
        )));
    }

    #[test]
    fn a_coordinate_that_will_not_parse_stops_the_import_and_points_at_the_row() {
        let text = "Ref,PosX (mm),PosY (mm),Rot\nR1,1.0,1.0,0\nR2,over there,2.0,0\n";
        match import(text, None) {
            Err(ImportError::BadNumber { row, field, text }) => {
                assert_eq!((row, field), (3, "x"));
                assert_eq!(text, "over there");
            }
            other => panic!("expected a located refusal, got {other:?}"),
        }
    }

    #[test]
    fn a_unit_typed_into_the_cell_is_tolerated() {
        let text = "Ref,PosX (mm),PosY (mm),Rot\nR1,1.5mm,2.5 mm,0\n";
        let i = import(text, None).expect("imports");
        let r1 = i.placements.first().expect("one");
        assert_eq!((r1.x_mm, r1.y_mm), (1.5, 2.5));
    }

    #[test]
    fn repeated_designators_are_kept_but_flagged() {
        // A panelised export legitimately repeats them; a single-board one should not.
        let text = "Ref,PosX (mm),PosY (mm),Rot\nR1,1.0,1.0,0\nR1,50.0,1.0,0\n";
        let i = import(text, None).expect("imports");
        assert_eq!(i.len(), 2, "both are kept — the caller decides what it means");
        assert!(i
            .warnings
            .contains(&ImportWarning::DuplicateDesignator { refdes: "R1".to_owned(), count: 2 }));
    }

    #[test]
    fn comments_and_blank_lines_are_skipped() {
        let text = "# exported by something\n\nRef,PosX (mm),PosY (mm),Rot\n\nR1,1.0,1.0,0\n";
        let i = import(text, None).expect("imports");
        assert_eq!(i.len(), 1);
    }

    #[test]
    fn a_file_whose_every_row_is_excluded_is_an_error_not_an_empty_success() {
        let text = "Designator,Mid X (mm),Mid Y (mm),Rotation,Layer\nR1,1.0,1.0,0,BottomLayer\n";
        assert_eq!(import(text, None), Err(ImportError::NothingToPlace));
    }

    #[test]
    fn an_empty_file_is_refused() {
        assert_eq!(import("", None), Err(ImportError::Empty));
        assert_eq!(import("   \n\n", None), Err(ImportError::Empty));
    }

    #[test]
    fn the_unit_conversions_are_the_real_ones() {
        assert_eq!(LengthUnit::Millimetre.to_mm(), 1.0);
        assert_eq!(LengthUnit::Mil.to_mm(), 0.0254);
        assert_eq!(LengthUnit::Inch.to_mm(), 25.4);
        assert_eq!(LengthUnit::from_header("Mid X (mil)"), Some(LengthUnit::Mil));
        assert_eq!(LengthUnit::from_header("PosX_mm"), Some(LengthUnit::Millimetre));
        assert_eq!(LengthUnit::from_header("Mid X (inch)"), Some(LengthUnit::Inch));
        assert_eq!(LengthUnit::from_header("PosX"), None);
    }
}
