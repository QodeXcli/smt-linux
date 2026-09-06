//! The `其他数据` (other data) section: global job values, kept scrubbed and raw.
//!
//! This trailer holds board-global settings — the reverse-engineering report and the
//! data together suggest fiducial coordinates, a board origin, and a vacuum reference
//! (the `156` that matches `gdsj.txt`) live here — but the **exact field positions are
//! not confirmed**, and the line also embeds a Windows path carrying an account name.
//!
//! Rather than invent a field mapping (which would be a fabricated default, and could
//! attach meaning to the wrong column), this module keeps the section as scrubbed raw
//! fields. Every field passes through [`crate::raw::scrub_field`] first, so no Windows
//! path and no licence fingerprint is ever stored. Interpreting the individual values
//! is a later task, gated on a live capture — see `CLAUDE.md`.

use smt_migration::record::Fields;
use smt_migration::section::Section;

use crate::raw::scrub_field;

/// The `其他数据` section as scrubbed rows of raw fields.
#[derive(Debug, Clone, PartialEq, Default)]
pub struct OtherData {
    rows: Vec<Vec<String>>,
    redactions: usize,
}

impl OtherData {
    /// Parse and scrub the section. Every field is run through
    /// [`crate::raw::scrub_field`] before it is stored.
    #[must_use]
    pub fn parse_section(section: &Section<'_>) -> Self {
        let mut rows = Vec::new();
        let mut redactions = 0;
        for (line, record) in section.rows() {
            let f = Fields::split(*line, record);
            let mut fields = Vec::with_capacity(f.len());
            for col in 0..f.len() {
                let raw = f.text_opt(col).unwrap_or("");
                let scrubbed = scrub_field(raw);
                if scrubbed != raw {
                    redactions += 1;
                }
                fields.push(scrubbed);
            }
            rows.push(fields);
        }
        OtherData { rows, redactions }
    }

    /// The scrubbed rows: one inner `Vec` of fields per line.
    #[must_use]
    pub fn rows(&self) -> &[Vec<String>] {
        &self.rows
    }

    /// How many fields were redacted (a Windows path or a fingerprint). Non-zero on the
    /// real files, which embed an account path — proof the scrubber fired.
    #[must_use]
    pub fn redactions(&self) -> usize {
        self.redactions
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::raw::REDACTED;
    use smt_migration::section::SectionedFile;

    fn section(text: &str) -> Section<'_> {
        SectionedFile::parse(text).sections().first().cloned().expect("one section")
    }

    #[test]
    fn scrubs_the_embedded_windows_path() {
        // A synthetic stand-in for the real line, which embeds C:\Users\<account>\...
        let text = "===***其他数据***===\r\n\
            -118.23,-292.72,0,156,C:\\Users\\someone\\Desktop\\prog\\board.txt,1,100\r\n";
        let other = OtherData::parse_section(&section(text));
        assert_eq!(other.redactions(), 1, "the path field must be redacted");
        let row = &other.rows()[0];
        assert!(row.iter().any(|field| field == REDACTED));
        assert!(
            !row.iter().any(|f| f.contains("Users")),
            "no account path may survive into the parsed job"
        );
        // Ordinary values are preserved.
        assert_eq!(row[0], "-118.23");
        assert_eq!(row[3], "156");
    }

    #[test]
    fn clean_line_has_no_redactions() {
        let text = "===***其他数据***===\r\n100,100,False,False,False,False\r\n";
        let other = OtherData::parse_section(&section(text));
        assert_eq!(other.redactions(), 0);
        assert_eq!(other.rows().len(), 1);
    }
}
