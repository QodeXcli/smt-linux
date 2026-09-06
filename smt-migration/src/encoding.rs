//! Encoding-aware text loading.
//!
//! The real machine files are a mix nobody would design on purpose, discovered by
//! sniffing the actual export:
//!
//! | Encoding | Files |
//! |---|---|
//! | UTF-16 LE with BOM | most of them — `pbsj`, `fzku`, `tpsj`, `xzsj`, the operating-params file … |
//! | UTF-8 with BOM | `fdsj.txt` |
//! | plain ASCII / UTF-8 | `.tup`, some small ones |
//!
//! A parser that assumed one encoding would silently mangle the others: read a UTF-16
//! file as bytes and every second byte is a NUL, so `-534.04` becomes `-\0\x005\0…` and
//! the number parse fails on data that is perfectly valid. So the first thing the
//! migration does with any file is normalise it to a Rust `String` here, choosing the
//! decoder from the byte-order mark, and — for a BOM-less file — from whether the bytes
//! look like UTF-16 (every other byte zero) or 8-bit text.
//!
//! There is no `unsafe` and no external dependency: `std::str` handles UTF-8, and the
//! UTF-16 path decodes code units by hand, which is a dozen lines and keeps the crate
//! dependency-light.

/// How a file's bytes were interpreted.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DetectedEncoding {
    /// UTF-8, with a byte-order mark that was stripped.
    Utf8Bom,
    /// UTF-8 or ASCII, no BOM.
    Utf8,
    /// UTF-16 little-endian, with a byte-order mark.
    Utf16LeBom,
    /// UTF-16 little-endian inferred from the byte pattern, no BOM.
    Utf16LeSniffed,
}

/// Why a file could not be decoded.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DecodeError {
    /// The UTF-8 bytes were not valid UTF-8.
    InvalidUtf8,
    /// The UTF-16 code units did not form valid text (an unpaired surrogate).
    InvalidUtf16,
    /// A UTF-16 file had an odd number of bytes, so it cannot be whole.
    TruncatedUtf16,
}

/// A decoded file: its text, with the encoding it turned out to be.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DecodedText {
    /// The text, BOM stripped, still with its original line endings.
    pub text: String,
    /// What the bytes turned out to be.
    pub encoding: DetectedEncoding,
}

const UTF8_BOM: [u8; 3] = [0xEF, 0xBB, 0xBF];
const UTF16LE_BOM: [u8; 2] = [0xFF, 0xFE];

/// Decode a file's raw bytes to text, detecting the encoding.
///
/// # Errors
/// [`DecodeError`] if the bytes are not valid in the detected encoding.
pub fn decode(bytes: &[u8]) -> Result<DecodedText, DecodeError> {
    if let Some(rest) = bytes.strip_prefix(&UTF8_BOM) {
        let text = core::str::from_utf8(rest).map_err(|_| DecodeError::InvalidUtf8)?;
        return Ok(DecodedText { text: text.to_owned(), encoding: DetectedEncoding::Utf8Bom });
    }
    if let Some(rest) = bytes.strip_prefix(&UTF16LE_BOM) {
        return Ok(DecodedText {
            text: decode_utf16le(rest)?,
            encoding: DetectedEncoding::Utf16LeBom,
        });
    }
    // No BOM. Distinguish UTF-16LE from 8-bit text by the tell-tale of UTF-16LE ASCII:
    // every second byte is zero. Requires an even length and at least one NUL in an odd
    // position, which 8-bit text of these files never has.
    if looks_like_utf16le(bytes) {
        return Ok(DecodedText {
            text: decode_utf16le(bytes)?,
            encoding: DetectedEncoding::Utf16LeSniffed,
        });
    }
    let text = core::str::from_utf8(bytes).map_err(|_| DecodeError::InvalidUtf8)?;
    Ok(DecodedText { text: text.to_owned(), encoding: DetectedEncoding::Utf8 })
}

/// Whether BOM-less `bytes` look like UTF-16 LE rather than 8-bit text.
fn looks_like_utf16le(bytes: &[u8]) -> bool {
    if bytes.len() < 2 || bytes.len() % 2 != 0 {
        return false;
    }
    // In UTF-16LE of these files (digits, ASCII punctuation, and CJK), the high byte of
    // an ASCII code unit is zero. Counting zero high bytes among the first many code
    // units cleanly separates the two: 8-bit text has essentially none.
    let mut zero_high = 0usize;
    let mut sampled = 0usize;
    for pair in bytes.chunks_exact(2).take(64) {
        sampled += 1;
        // chunks_exact(2) yields slices of exactly two, so [1] is in bounds.
        if pair.get(1) == Some(&0) {
            zero_high += 1;
        }
    }
    sampled > 0 && zero_high * 2 >= sampled
}

/// Decode little-endian UTF-16 code units (no BOM) to a `String`.
fn decode_utf16le(bytes: &[u8]) -> Result<String, DecodeError> {
    if bytes.len() % 2 != 0 {
        return Err(DecodeError::TruncatedUtf16);
    }
    let units: Vec<u16> = bytes
        .chunks_exact(2)
        .map(|p| {
            u16::from_le_bytes([p.first().copied().unwrap_or(0), p.get(1).copied().unwrap_or(0)])
        })
        .collect();
    char::decode_utf16(units).collect::<Result<String, _>>().map_err(|_| DecodeError::InvalidUtf16)
}

/// Split decoded text into logical records: non-empty lines, trimmed of `\r`, skipping
/// blank lines. Section headers (the `===***…***===` markers) are returned too; callers
/// filter them where they mean "new section".
#[must_use]
pub fn records(text: &str) -> Vec<&str> {
    text.lines().map(|l| l.trim_end_matches('\r')).filter(|l| !l.is_empty()).collect()
}

/// Whether a record is one of the legacy section-header markers, e.g.
/// `===***飞达坐标数据***===`.
#[must_use]
pub fn is_section_header(record: &str) -> bool {
    record.starts_with("===") && record.contains("***")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn utf16le_bytes(s: &str, bom: bool) -> Vec<u8> {
        let mut out = Vec::new();
        if bom {
            out.extend_from_slice(&UTF16LE_BOM);
        }
        for u in s.encode_utf16() {
            out.extend_from_slice(&u.to_le_bytes());
        }
        out
    }

    #[test]
    fn utf8_with_bom_is_decoded_and_the_bom_stripped() {
        let mut bytes = UTF8_BOM.to_vec();
        bytes.extend_from_slice("1,,,-534.04,-405.19".as_bytes());
        let d = decode(&bytes).expect("decodes");
        assert_eq!(d.encoding, DetectedEncoding::Utf8Bom);
        assert!(d.text.starts_with('1'), "the BOM must not survive into the text");
    }

    #[test]
    fn utf16le_with_bom_round_trips_a_chinese_header() {
        let bytes = utf16le_bytes("===***飞达坐标数据***===\r\n1,-534.04", true);
        let d = decode(&bytes).expect("decodes");
        assert_eq!(d.encoding, DetectedEncoding::Utf16LeBom);
        assert!(d.text.contains("飞达坐标数据"));
        assert!(d.text.contains("-534.04"));
    }

    #[test]
    fn a_bomless_utf16_file_is_sniffed_not_read_as_bytes() {
        // This is the bug the sniffing prevents: without it, "-534.04" read as bytes has
        // a NUL after every character and every number parse fails.
        let bytes = utf16le_bytes("156\r\nFalse", false);
        let d = decode(&bytes).expect("decodes");
        assert_eq!(d.encoding, DetectedEncoding::Utf16LeSniffed);
        assert_eq!(records(&d.text), vec!["156", "False"]);
    }

    #[test]
    fn plain_ascii_is_not_mistaken_for_utf16() {
        let d = decode(b"0603,503,0.3,False\r\nSOT-23,503").expect("decodes");
        assert_eq!(d.encoding, DetectedEncoding::Utf8);
        assert_eq!(records(&d.text), vec!["0603,503,0.3,False", "SOT-23,503"]);
    }

    #[test]
    fn records_skip_blank_lines_and_strip_carriage_returns() {
        assert_eq!(records("a\r\n\r\nb\r\n"), vec!["a", "b"]);
    }

    #[test]
    fn section_headers_are_recognised() {
        assert!(is_section_header("===***其他数据***==="));
        assert!(!is_section_header("1,,,-534.04,-405.19"));
    }

    #[test]
    fn an_odd_length_utf16_file_is_a_clean_error_not_a_panic() {
        let mut bytes = UTF16LE_BOM.to_vec();
        bytes.push(0x31); // one stray byte
        assert_eq!(decode(&bytes), Err(DecodeError::TruncatedUtf16));
    }
}
