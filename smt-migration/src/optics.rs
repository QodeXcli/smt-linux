//! `xjsj.txt` — system parameters, including the camera calibration.
//!
//! The file is line-positional, not one row per record. The values that matter for
//! calibration, with their real values, which match the reverse-engineering report
//! exactly:
//!
//! ```text
//! line 5 (index 4): -295.04   camera optical centre X
//! line 6 (index 5): -315.55   camera optical centre Y
//! line 12:          True,1.5,6.4,-0.1,14.4,0.0,…   flag, pixel scales, distortion X
//! line 13:          14.7,-0.4,24.5,…               distortion Y coefficients
//! ```
//!
//! # What is typed and what is kept raw
//!
//! The optical centre is unambiguous and is typed. The pixel scales and distortion
//! coefficients are **not** unambiguous: three scale factors (1.5, 6.4, 14.4) appear
//! interleaved with distortion terms on one line, with no stated mapping to the two
//! cameras, and no stated polynomial form for the distortion. The migration plan flags
//! both as open questions. So this parser preserves those two lines as raw `f64`
//! vectors rather than assigning scales to cameras or coefficients to a model it cannot
//! confirm — the same discipline the rest of the migration follows. The Halcon
//! calibration tuples in `Mark.tup` / `xz.tup` are the authoritative distortion model
//! and should be used in preference to re-deriving one from these numbers.

use crate::encoding::records;

/// The camera calibration extracted from `xjsj.txt`.
#[derive(Debug, Clone, PartialEq)]
pub struct CameraCalibration {
    /// Optical centre X, machine millimetres.
    pub center_x_mm: f64,
    /// Optical centre Y, machine millimetres.
    pub center_y_mm: f64,
    /// The raw fields of the pixel-scale / distortion-X line, verbatim, minus the
    /// leading boolean flag. The three pixel scales (≈1.5, 6.4, 14.4) live among these,
    /// but which is which camera is not stated, so they are not split out here.
    pub scale_distortion_x_raw: Vec<f64>,
    /// The raw fields of the distortion-Y line, verbatim.
    pub distortion_y_raw: Vec<f64>,
}

/// Why the camera calibration could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OpticsError {
    /// The file has fewer lines than the optical-centre rows require.
    TooShort {
        /// Lines actually present.
        lines: usize,
    },
    /// An optical-centre value did not parse as a number.
    CenterNotANumber {
        /// Which axis.
        axis: char,
        /// The offending text.
        value: String,
    },
}

/// Line index (0-based) of the optical centre X in `xjsj.txt`.
pub const CENTER_X_LINE: usize = 4;
/// Line index of the optical centre Y.
pub const CENTER_Y_LINE: usize = 5;

/// Parse the camera calibration out of `xjsj.txt`.
///
/// # Errors
/// [`OpticsError`] if the file is too short or the optical centre is malformed. The
/// scale/distortion lines are located by finding the first two comma-bearing lines
/// after the centre, and are tolerated as absent (empty vectors) rather than errored,
/// since only the centre is load-bearing.
pub fn parse_camera(text: &str) -> Result<CameraCalibration, OpticsError> {
    let lines = records(text);
    let get = |i: usize, axis: char| -> Result<f64, OpticsError> {
        let raw = lines.get(i).ok_or(OpticsError::TooShort { lines: lines.len() })?;
        raw.parse::<f64>()
            .map_err(|_| OpticsError::CenterNotANumber { axis, value: (*raw).to_owned() })
    };
    let center_x_mm = get(CENTER_X_LINE, 'X')?;
    let center_y_mm = get(CENTER_Y_LINE, 'Y')?;

    // The two multi-field calibration lines are the first comma-bearing lines after the
    // centre. Parse each field, dropping a leading non-numeric flag like "True".
    let mut multi: Vec<Vec<f64>> = lines
        .iter()
        .skip(CENTER_Y_LINE + 1)
        .filter(|l| l.contains(','))
        .take(2)
        .map(|l| l.split(',').filter_map(|f| f.trim().parse::<f64>().ok()).collect())
        .collect();
    let distortion_y_raw = multi.pop().unwrap_or_default();
    let scale_distortion_x_raw = multi.pop().unwrap_or_default();

    Ok(CameraCalibration { center_x_mm, center_y_mm, scale_distortion_x_raw, distortion_y_raw })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "20000\r\n200\r\n5\r\n80\r\n-295.04\r\n-315.55\r\n-17\r\n1\r\n\
        1000\r\n9\r\nTrue\r\n\
        True,1.5,6.4,-0.1,14.4,0.0,1,1,0.0,-0.2,27.4,-0.5\r\n\
        14.7,-0.4,24.5,0.0,-3.7,0.0,6.6,-0.7\r\nFalse\r\n";

    #[test]
    fn optical_centre_matches_the_report() {
        let c = parse_camera(SAMPLE).expect("parses");
        assert_eq!(c.center_x_mm, -295.04);
        assert_eq!(c.center_y_mm, -315.55);
    }

    #[test]
    fn the_pixel_scales_are_present_in_the_raw_line_but_not_forced_into_a_mapping() {
        let c = parse_camera(SAMPLE).expect("parses");
        // The three documented scales appear somewhere in the raw line; we assert their
        // presence without claiming which camera each belongs to.
        for scale in [1.5, 6.4, 14.4] {
            assert!(
                c.scale_distortion_x_raw.contains(&scale),
                "scale {scale} should survive into the raw vector"
            );
        }
        assert!(c.distortion_y_raw.contains(&14.7));
    }

    #[test]
    fn a_truncated_file_is_a_clean_error() {
        assert!(matches!(parse_camera("20000\r\n200\r\n"), Err(OpticsError::TooShort { .. })));
    }
}
