//! `贴片机运行参数.txt` — machine operating data, with secrets redacted on the way in.
//!
//! This file mixes tuned motion parameters with two things that must never enter the
//! repository:
//!
//! - a **software licence fingerprint** — a 32-hex-character token, which
//!   also lives alone in `dsznkj.bf`;
//! - a **Windows path containing the operator's account name**.
//!
//! The reverse-engineering report already leaked SMB credentials into git once; that
//! was cleaned up, and this parser makes sure the licence fingerprint does not repeat
//! the mistake. [`parse`] detects both and replaces them with a marker *before* any
//! value is stored, and records that a redaction happened. The redacted material is not
//! returned by any accessor — there is no way to get it back out of the parsed result.
//!
//! The load-bearing value recovered here is the **axis travel-limit line**,
//! `-660,-430,100,30`, which confirms X = -660 mm and Y = -430 mm (matching the report
//! and `smt_contract::migration::LEGACY_X_LIMIT_MM` / `_Y_LIMIT_MM`). The remaining
//! numeric blocks — head park positions, nozzle-library coordinates — are preserved as
//! raw rows, since their column semantics are not documented.

use crate::encoding::records;

/// A redaction that was applied while parsing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Redaction {
    /// A 32-hex-character licence fingerprint was removed.
    LicenceFingerprint,
    /// A filesystem path (which contained an account name) was removed.
    FilesystemPath,
}

/// The axis travel limits recovered from the operating-params file.
#[derive(Debug, Clone, PartialEq)]
pub struct AxisTravelLimits {
    /// X negative travel limit, millimetres (real value -660).
    pub x_limit_mm: f64,
    /// Y negative travel limit, millimetres (real value -430).
    pub y_limit_mm: f64,
    /// The remaining values on the limit line, kept raw (e.g. `100, 30`).
    pub rest_raw: Vec<f64>,
}

/// The parsed operating-params file, secrets already removed.
#[derive(Debug, Clone, PartialEq)]
pub struct MachineParams {
    /// Axis travel limits, if the limit line was found.
    pub axis_limits: Option<AxisTravelLimits>,
    /// Every data row, verbatim, **after** redaction. Safe to serialise.
    pub redacted_rows: Vec<String>,
    /// What was removed. Non-empty means the raw file carried secrets that this parser
    /// kept out of the result.
    pub redactions: Vec<Redaction>,
}

/// Whether a field is a 32-character hex token (a licence fingerprint).
fn is_hex_fingerprint(field: &str) -> bool {
    field.len() == 32 && field.bytes().all(|b| b.is_ascii_hexdigit())
}

/// Whether a field looks like a filesystem path carrying an account name.
fn is_filesystem_path(field: &str) -> bool {
    field.contains(":\\") || field.contains('\\') || field.contains("/Users/")
}

/// The marker substituted for redacted material.
pub const REDACTED: &str = "[REDACTED]";

/// Parse the operating-params file, redacting secrets before anything is stored.
///
/// The limit line is identified structurally: the first row of exactly four-plus
/// numeric fields whose first two are large negative numbers in the X/Y travel range.
/// This avoids hard-coding a line index, which would break if the file gains a row.
#[must_use]
pub fn parse(text: &str) -> MachineParams {
    let mut redactions = Vec::new();
    let mut redacted_rows = Vec::new();
    let mut axis_limits = None;

    for record in records(text) {
        // Redact field by field so a legitimate value on the same row survives.
        let mut safe_fields = Vec::new();
        for field in record.split(',') {
            let trimmed = field.trim();
            if is_hex_fingerprint(trimmed) {
                if !redactions.contains(&Redaction::LicenceFingerprint) {
                    redactions.push(Redaction::LicenceFingerprint);
                }
                safe_fields.push(REDACTED);
            } else if is_filesystem_path(trimmed) {
                if !redactions.contains(&Redaction::FilesystemPath) {
                    redactions.push(Redaction::FilesystemPath);
                }
                safe_fields.push(REDACTED);
            } else {
                safe_fields.push(field);
            }
        }
        let safe_row = safe_fields.join(",");

        if axis_limits.is_none() {
            if let Some(limits) = try_axis_limits(&safe_row) {
                axis_limits = Some(limits);
            }
        }
        redacted_rows.push(safe_row);
    }

    MachineParams { axis_limits, redacted_rows, redactions }
}

/// Recognise the axis-limit line: four+ numbers, first two large-negative in the
/// plausible X/Y travel range.
fn try_axis_limits(row: &str) -> Option<AxisTravelLimits> {
    let nums: Vec<f64> = row.split(',').filter_map(|f| f.trim().parse::<f64>().ok()).collect();
    if nums.len() < 4 {
        return None;
    }
    // len >= 4 was just checked, so [0], [1] and [2..] are in bounds.
    let (Some(&x), Some(&y)) = (nums.first(), nums.get(1)) else {
        return None;
    };
    // The real limits are -660 and -430. Accept a generous band so a slightly different
    // machine still matches, but not so wide that a coordinate row is mistaken for it.
    let in_x_range = (-2000.0..=-200.0).contains(&x);
    let in_y_range = (-2000.0..=-200.0).contains(&y);
    if in_x_range && in_y_range {
        Some(AxisTravelLimits {
            x_limit_mm: x,
            y_limit_mm: y,
            rest_raw: nums.get(2..).unwrap_or(&[]).to_vec(),
        })
    } else {
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_licence_fingerprint_is_redacted_before_storage() {
        let text = "-228.57,-366.01,-464.25,-79.36,A1B2C3D4E5F60718293A4B5C6D7E8F90,200,25\r\n";
        let m = parse(text);
        assert!(m.redactions.contains(&Redaction::LicenceFingerprint));
        // The fingerprint must appear nowhere in the result.
        let all = m.redacted_rows.join("|");
        assert!(!all.contains("A1B2C3D4"), "the licence hash must not survive parsing");
        assert!(all.contains(REDACTED));
        // The legitimate numbers on the same row survive.
        assert!(all.contains("-228.57") && all.contains("200"));
    }

    #[test]
    fn a_windows_path_with_an_account_name_is_redacted() {
        let text = "0.00,0.00,50,0,C:\\Users\\someone\\Desktop\\prog.txt,86,1,English\r\n";
        let m = parse(text);
        assert!(m.redactions.contains(&Redaction::FilesystemPath));
        assert!(!m.redacted_rows.join("|").contains("Users"));
    }

    #[test]
    fn the_axis_limit_line_is_recognised_structurally() {
        let text = "900,900,300,500\r\n-660,-430,100,30\r\n78.16,58.11,55.80,58.08\r\n";
        let m = parse(text);
        let limits = m.axis_limits.expect("limit line found");
        assert_eq!(limits.x_limit_mm, -660.0);
        assert_eq!(limits.y_limit_mm, -430.0);
        assert_eq!(limits.rest_raw, vec![100.0, 30.0]);
    }

    #[test]
    fn a_clean_file_records_no_redactions() {
        let m = parse("100,100,100\r\n-660,-430,100,30\r\n");
        assert!(m.redactions.is_empty());
    }
}
