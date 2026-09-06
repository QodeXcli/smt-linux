//! Splitting a job file into its four known sections, and scrubbing secrets.
//!
//! The placement files carry four `===***…***===` sections in a fixed order. This
//! module classifies each header into a [`JobSectionKind`] so the higher layers never
//! match on raw Chinese header text, and provides the redaction used before any
//! `其他数据` field is retained.

use smt_migration::section::{Section, SectionedFile};

/// Which of the four known sections a header names.
///
/// Classification is by *substring*, because the exported files are not perfectly
/// consistent: the panel header appears as both `拼板数据` and `拼版数据` (板 vs. 版)
/// across files, and both must resolve to [`JobSectionKind::PanelArray`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum JobSectionKind {
    /// `贴放文件` — the placement list.
    Placement,
    /// `飞达坐标数据` — the feeder table (same layout as `fdsj.txt`).
    FeederTable,
    /// `拼板数据` / `拼版数据` — the panel array.
    PanelArray,
    /// `其他数据` — global data (fiducials, origin, machine path).
    OtherData,
    /// A header the job layer does not recognise. Preserved, never guessed at.
    Unknown,
}

impl JobSectionKind {
    /// Classify a raw header line.
    #[must_use]
    pub fn classify(header: &str) -> Self {
        if header.contains("贴放") {
            Self::Placement
        } else if header.contains("飞达") {
            Self::FeederTable
        } else if header.contains("拼板") || header.contains("拼版") {
            Self::PanelArray
        } else if header.contains("其他") {
            Self::OtherData
        } else {
            Self::Unknown
        }
    }
}

/// A job file split into classified sections, borrowing from the decoded text.
#[derive(Debug, Clone)]
pub struct RawJob<'a> {
    file: SectionedFile<'a>,
}

impl<'a> RawJob<'a> {
    /// Split already-decoded text into classified sections.
    #[must_use]
    pub fn parse(text: &'a str) -> Self {
        RawJob { file: SectionedFile::parse(text) }
    }

    /// The first section classified as `kind`, if present.
    #[must_use]
    pub fn section(&self, kind: JobSectionKind) -> Option<&Section<'a>> {
        self.file.sections().iter().find(|s| s.header.map(JobSectionKind::classify) == Some(kind))
    }

    /// Every section header the file carried that this layer does not recognise.
    /// Surfaced so an unexpected file shape is visible, not silently dropped.
    #[must_use]
    pub fn unknown_headers(&self) -> Vec<&'a str> {
        self.file
            .sections()
            .iter()
            .filter(|s| s.header.map(JobSectionKind::classify) == Some(JobSectionKind::Unknown))
            .filter_map(|s| s.header)
            .collect()
    }
}

/// The token substituted for a redacted secret.
pub const REDACTED: &str = "[REDACTED]";

/// Scrub one comma-field of anything that must never reach the repository:
///
/// * a Windows absolute path (`C:\Users\…`) — carries an account name;
/// * a bare `\Users\…` fragment — same, without the drive letter;
/// * a 32-character uppercase-hex token — the software licence fingerprint.
///
/// A field that matches is replaced wholesale with [`REDACTED`]; anything else is
/// returned unchanged. This mirrors [`smt_migration::machine`]'s redaction so the two
/// entry points into the legacy data cannot diverge on what counts as a secret.
#[must_use]
pub fn scrub_field(field: &str) -> String {
    if is_windows_path(field) || is_hex_fingerprint(field) {
        REDACTED.to_owned()
    } else {
        field.to_owned()
    }
}

fn is_windows_path(field: &str) -> bool {
    // `X:\...` drive-letter path, matched as a byte-slice pattern to avoid indexing
    // (workspace lint `indexing_slicing`).
    let drive_prefixed =
        matches!(field.as_bytes(), [d, b':', b'\\', ..] if d.is_ascii_alphabetic());
    drive_prefixed || field.contains("\\Users\\")
}

fn is_hex_fingerprint(field: &str) -> bool {
    field.len() == 32 && field.bytes().all(|b| b.is_ascii_digit() || (b'A'..=b'F').contains(&b))
}

#[cfg(test)]
mod tests {
    use super::*;

    const FOUR_SECTIONS: &str = "===***贴放文件***===\r\n\
        1,0201/R4K7,-1.24,-1.46,90,27,4,2,3,运行,试贴,读取,删除,上移,下移,True,U4,\r\n\
        ===***飞达坐标数据***===\r\n\
        16,0201/R4K7,0201,-334.89,-403.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        ===***拼板数据***===\r\n\
        1,-118.56,-192.62,修改,False,\r\n\
        ===***其他数据***===\r\n\
        -118.23,-292.72,0\r\n";

    #[test]
    fn classifies_every_known_header() {
        assert_eq!(JobSectionKind::classify("===***贴放文件***==="), JobSectionKind::Placement);
        assert_eq!(
            JobSectionKind::classify("===***飞达坐标数据***==="),
            JobSectionKind::FeederTable
        );
        assert_eq!(JobSectionKind::classify("===***拼板数据***==="), JobSectionKind::PanelArray);
        // The 版 variant must land on the same kind as the 板 variant.
        assert_eq!(JobSectionKind::classify("===***拼版数据***==="), JobSectionKind::PanelArray);
        assert_eq!(JobSectionKind::classify("===***其他数据***==="), JobSectionKind::OtherData);
        assert_eq!(JobSectionKind::classify("===***something***==="), JobSectionKind::Unknown);
    }

    #[test]
    fn finds_each_section() {
        let raw = RawJob::parse(FOUR_SECTIONS);
        assert!(raw.section(JobSectionKind::Placement).is_some());
        assert!(raw.section(JobSectionKind::FeederTable).is_some());
        assert!(raw.section(JobSectionKind::PanelArray).is_some());
        assert!(raw.section(JobSectionKind::OtherData).is_some());
        assert!(raw.unknown_headers().is_empty());
    }

    #[test]
    fn scrubs_a_windows_path_and_a_fingerprint() {
        assert_eq!(scrub_field(r"C:\Users\someone\Desktop\x.txt"), REDACTED);
        assert_eq!(scrub_field(r"\Users\someone\x.txt"), REDACTED);
        assert_eq!(scrub_field("A1B2C3D4E5F60718293A4B5C6D7E8F90"), REDACTED);
        // Ordinary data is untouched.
        assert_eq!(scrub_field("-118.23"), "-118.23");
        assert_eq!(scrub_field("156"), "156");
        // A 32-char string that is not all hex is not a fingerprint.
        assert_eq!(
            scrub_field("G1B2C3D4E5F60718293A4B5C6D7E8F90"),
            "G1B2C3D4E5F60718293A4B5C6D7E8F90"
        );
    }
}
