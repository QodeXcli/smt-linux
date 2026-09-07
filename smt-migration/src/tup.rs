//! Parser for HALCON tuple (`.tup`) files — the authoritative camera geometric model.
//!
//! `write_tuple` writes an ASCII file: a count line, then one `<type> <value>` line per
//! element (HALCON type codes: `1` = long, `2` = double, `4` = string). The machine's
//! `Mark.tup`, `xz.tup`, `xz0.tup` each hold **6 doubles**, which is a HALCON `HomMat2D`
//! — a 2×3 affine transform mapping camera pixels to machine millimetres.
//!
//! This is what closes the `xjsj.txt:distortion` migration gap. The loose six/eight
//! coefficients in `xjsj.txt` had no stated polynomial form and could not be applied; the
//! `.tup` files are a well-defined affine model and *are* the authoritative one (see the
//! gap's own resolution). The values are still **migrated, not freshly validated** — a
//! calibration run should confirm them — but the model is no longer ambiguous.

/// A parsed HALCON `HomMat2D`: the 2×3 affine
/// `[[m00, m01, m02], [m10, m11, m12]]`, applied as
/// `(x, y) → (m00·x + m01·y + m02, m10·x + m11·y + m12)`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HomMat2D {
    /// Row 0, col 0 (x scale / rotation term).
    pub m00: f64,
    /// Row 0, col 1 (x shear term).
    pub m01: f64,
    /// Row 0, col 2 (x translation).
    pub m02: f64,
    /// Row 1, col 0 (y shear term).
    pub m10: f64,
    /// Row 1, col 1 (y scale / rotation term).
    pub m11: f64,
    /// Row 1, col 2 (y translation).
    pub m12: f64,
}

impl HomMat2D {
    /// Map a pixel coordinate through the transform to machine millimetres.
    #[must_use]
    pub fn apply(&self, x: f64, y: f64) -> (f64, f64) {
        (
            self.m00 * x + self.m01 * y + self.m02,
            self.m10 * x + self.m11 * y + self.m12,
        )
    }

    /// The diagonal scale factors `(m00, m11)` — roughly mm per pixel — a useful sanity
    /// check that the tuple really is a camera transform.
    #[must_use]
    pub fn scale(&self) -> (f64, f64) {
        (self.m00, self.m11)
    }

    /// The translation `(m02, m12)` in machine millimetres.
    #[must_use]
    pub fn translation(&self) -> (f64, f64) {
        (self.m02, self.m12)
    }
}

/// Why a `.tup` file could not be parsed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TupError {
    /// The file was empty (no count line).
    Empty,
    /// The count line was not a number.
    BadCount,
    /// Element at this index was missing or not a `<type> <value>` line with a number.
    BadElement(usize),
    /// The tuple did not have exactly 6 doubles, so it is not a `HomMat2D`.
    NotHomMat2D(usize),
}

impl std::fmt::Display for TupError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            TupError::Empty => write!(f, "empty tuple file"),
            TupError::BadCount => write!(f, "first line is not an element count"),
            TupError::BadElement(i) => write!(f, "element {i} is missing or malformed"),
            TupError::NotHomMat2D(n) => write!(f, "expected 6 doubles for a HomMat2D, got {n}"),
        }
    }
}

impl std::error::Error for TupError {}

/// Parse the numeric values from a HALCON `.tup` file, in order.
///
/// # Errors
/// [`TupError`] on a missing/malformed count line or element.
pub fn parse_values(text: &str) -> Result<Vec<f64>, TupError> {
    let mut lines = text.lines();
    let count: usize = lines
        .next()
        .ok_or(TupError::Empty)?
        .trim()
        .parse()
        .map_err(|_| TupError::BadCount)?;
    let mut out = Vec::with_capacity(count);
    for i in 0..count {
        let line = lines.next().ok_or(TupError::BadElement(i))?;
        // "<type> <value>" — we keep the value; type 2 is double, which is all these are.
        let value = line
            .split_whitespace()
            .nth(1)
            .and_then(|s| s.parse::<f64>().ok())
            .ok_or(TupError::BadElement(i))?;
        out.push(value);
    }
    Ok(out)
}

/// Parse a `.tup` file as a [`HomMat2D`] (exactly 6 doubles).
///
/// # Errors
/// [`TupError`] for a malformed file, or [`TupError::NotHomMat2D`] if the tuple is not
/// exactly 6 elements.
pub fn parse_hom_mat2d(text: &str) -> Result<HomMat2D, TupError> {
    let v = parse_values(text)?;
    match v.as_slice() {
        [m00, m01, m02, m10, m11, m12] => Ok(HomMat2D {
            m00: *m00,
            m01: *m01,
            m02: *m02,
            m10: *m10,
            m11: *m11,
            m12: *m12,
        }),
        other => Err(TupError::NotHomMat2D(other.len())),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // The machine's real Mark.tup (camera → machine affine).
    const MARK_TUP: &str = "06\n\
        2 -1.6030780436483753e-002\n\
        2 3.1102986225891820e-005\n\
        2 2.5697626706104440e-002\n\
        2 -6.3264964729023687e-005\n\
        2 -1.6080385927744564e-002\n\
        2 -3.9218576687029785e-002\n";

    // The machine's real xz0.tup — the one with a large translation.
    const XZ0_TUP: &str = "06\n\
        2 -3.6281953768924749e-002\n\
        2 -5.9304938705058549e-004\n\
        2 1.8151851064310613e+001\n\
        2 -7.4141067662982950e-004\n\
        2 3.6361010169711078e-002\n\
        2 -2.3750236233239953e+001\n";

    #[test]
    fn parses_the_real_mark_tup_as_a_hommat2d() {
        let m = parse_hom_mat2d(MARK_TUP).expect("valid HomMat2D");
        assert!((m.m00 - -0.016_030_780_436_483_753).abs() < 1e-15);
        assert!((m.m11 - -0.016_080_385_927_744_564).abs() < 1e-15);
        // A near-origin correction: translation is small on the mark camera.
        let (tx, ty) = m.translation();
        assert!(tx.abs() < 0.1 && ty.abs() < 0.1);
    }

    #[test]
    fn xz0_carries_the_real_camera_offset() {
        let m = parse_hom_mat2d(XZ0_TUP).expect("valid HomMat2D");
        let (tx, ty) = m.translation();
        assert!((tx - 18.151_851_064_310_613).abs() < 1e-12);
        assert!((ty - -23.750_236_233_239_953).abs() < 1e-12);
        // Scale ~0.036 mm/pixel — a plausible camera scale, sanity-checking the parse.
        let (sx, sy) = m.scale();
        assert!((sx.abs() - 0.036).abs() < 0.005 && (sy.abs() - 0.036).abs() < 0.005);
    }

    #[test]
    fn apply_maps_a_pixel_through_the_affine() {
        let m = parse_hom_mat2d(XZ0_TUP).unwrap();
        // The origin pixel maps to the translation.
        assert_eq!(m.apply(0.0, 0.0), m.translation());
    }

    #[test]
    fn malformed_tuples_are_rejected_not_defaulted() {
        assert_eq!(parse_hom_mat2d(""), Err(TupError::Empty));
        assert_eq!(parse_hom_mat2d("notanumber\n"), Err(TupError::BadCount));
        assert_eq!(parse_hom_mat2d("2\n2 1.0\n2 2.0\n"), Err(TupError::NotHomMat2D(2)));
        assert!(matches!(parse_hom_mat2d("3\n2 1.0\n"), Err(TupError::BadElement(1))));
    }
}
