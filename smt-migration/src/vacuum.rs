//! `gdsj.txt` — vacuum sensor threshold.
//!
//! The whole file is two lines:
//!
//! ```text
//! 156
//! False
//! ```
//!
//! `156` is read here as the seated-vacuum ADC threshold, matching the report and
//! `smt_contract::pneumatic::LEGACY_SEATED_ADC`. The report additionally quoted a trip
//! value of 150, but that number is **not in this file** — it is either firmware-side or
//! was inferred. The `False` is an undocumented flag, preserved but not interpreted.
//!
//! # ⚠ 2026-09-13: that reading is disputed, and by the vendor's own binary
//!
//! The vendor's rail-width handler **writes the PCB rail width into `gdsj.txt`** after
//! commanding the width motor (`docs/udp-protocol.md` §10.29). And `156` is a perfectly
//! ordinary board width in millimetres — one that satisfies the vendor's own
//! `当前宽度不能小于60mm` ("the width cannot be less than 60 mm") bound.
//!
//! The file holds **one** number. Two quantities claim it:
//!
//! | reading | evidence |
//! |---|---|
//! | seated-vacuum ADC threshold | the reverse-engineering report |
//! | PCB rail width, mm | the vendor's own decompiled write path |
//!
//! ⚠ This parser is **not** changed on the strength of that, because a plausible second
//! reading is not a refutation of the first — and swapping one unproven meaning for
//! another would be the same mistake in the other direction. What changes is that the
//! ambiguity is now a **blocking** `MigrationGap`
//! (`smt_contract::migration`, `gdsj.txt:line1`), so no profile freezes and no vacuum
//! interlock arms on a number whose *source* is in dispute.
//!
//! ⚠ The type is still named `VacuumConfig` and the field `seated_threshold_adc`. Renaming
//! them to something neutral would hide the dispute behind tidy vocabulary; the name states
//! a claim, and the claim is exactly what is being questioned. One line of the vendor's IL —
//! which line of this file `p032oDU5VJ` / `MFt2KAKgkA` write to — settles it.

use crate::encoding::records;

/// The parsed vacuum configuration.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VacuumConfig {
    /// Seated-vacuum threshold, ADC counts.
    pub seated_threshold_adc: i64,
    /// The trailing flag, kept verbatim; its meaning is undocumented.
    pub flag: Option<bool>,
}

/// Why the vacuum config could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum VacuumError {
    /// The file was empty.
    Empty,
    /// The threshold line was not an integer.
    ThresholdNotAnInteger {
        /// The offending text.
        value: String,
    },
}

/// Parse `gdsj.txt`.
///
/// # Errors
/// [`VacuumError`] if the file is empty or the threshold is not an integer.
pub fn parse(text: &str) -> Result<VacuumConfig, VacuumError> {
    let lines = records(text);
    let first = lines.first().ok_or(VacuumError::Empty)?;
    let seated_threshold_adc = first
        .parse::<i64>()
        .map_err(|_| VacuumError::ThresholdNotAnInteger { value: (*first).to_owned() })?;
    let flag = lines.get(1).and_then(|l| match l.trim() {
        s if s.eq_ignore_ascii_case("true") => Some(true),
        s if s.eq_ignore_ascii_case("false") => Some(false),
        _ => None,
    });
    Ok(VacuumConfig { seated_threshold_adc, flag })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_the_threshold_and_flag() {
        let v = parse("156\r\nFalse\r\n").expect("parses");
        assert_eq!(v.seated_threshold_adc, 156);
        assert_eq!(v.flag, Some(false));
    }

    #[test]
    fn an_empty_file_is_a_clean_error() {
        assert_eq!(parse(""), Err(VacuumError::Empty));
    }
}
