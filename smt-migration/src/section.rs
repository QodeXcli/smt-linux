//! Splitting a legacy file into its `===***…***===` sections.
//!
//! Several files carry more than one section — `fdsj.txt` has the feeder table plus an
//! `===***其他数据***===` (other data) trailer, and `tpsj.txt` has a tray table followed
//! by one coordinate block per tray. A section is a header line plus the records up to
//! the next header (or end of file). A file with no header at all is one anonymous
//! section, so callers do not special-case it.

use crate::encoding::{is_section_header, records};

/// One section: an optional header and its data records with line numbers.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Section<'a> {
    /// The header text, e.g. `===***飞达坐标数据***===`, or `None` for a leading
    /// headerless section.
    pub header: Option<&'a str>,
    /// `(1-based line number, record text)` for each data row.
    rows: Vec<(usize, &'a str)>,
}

impl<'a> Section<'a> {
    /// The data rows, as `(line, text)`.
    #[must_use]
    pub fn rows(&self) -> &[(usize, &'a str)] {
        &self.rows
    }
}

/// A whole file split into sections.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SectionedFile<'a> {
    sections: Vec<Section<'a>>,
}

impl<'a> SectionedFile<'a> {
    /// Split decoded text into sections. Line numbers count every non-blank line so
    /// that error messages point at the real line in the file.
    #[must_use]
    pub fn parse(text: &'a str) -> Self {
        let mut sections: Vec<Section<'a>> = Vec::new();
        let mut current: Option<Section<'a>> = None;
        for (i, record) in records(text).into_iter().enumerate() {
            let line = i + 1;
            if is_section_header(record) {
                if let Some(done) = current.take() {
                    sections.push(done);
                }
                current = Some(Section { header: Some(record), rows: Vec::new() });
            } else {
                let sect = current.get_or_insert(Section { header: None, rows: Vec::new() });
                sect.rows.push((line, record));
            }
        }
        if let Some(done) = current.take() {
            sections.push(done);
        }
        SectionedFile { sections }
    }

    /// Every section, in order.
    #[must_use]
    pub fn sections(&self) -> &[Section<'a>] {
        &self.sections
    }

    /// The first section, whether or not it has a header. Convenient for the many files
    /// that are a single table.
    #[must_use]
    pub fn primary(&self) -> Option<&Section<'a>> {
        self.sections.first()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_file_with_two_sections_splits_at_the_second_header() {
        let f = SectionedFile::parse("===***A***===\r\n1,2\r\n3,4\r\n===***B***===\r\n5,6\r\n");
        assert_eq!(f.sections().len(), 2);
        assert_eq!(f.sections()[0].header, Some("===***A***==="));
        assert_eq!(f.sections()[0].rows().len(), 2);
        assert_eq!(f.sections()[1].header, Some("===***B***==="));
        assert_eq!(f.sections()[1].rows(), &[(5, "5,6")]);
    }

    #[test]
    fn a_headerless_file_is_one_anonymous_section() {
        let f = SectionedFile::parse("1,2\r\n3,4\r\n");
        assert_eq!(f.sections().len(), 1);
        assert_eq!(f.primary().and_then(|s| s.header), None);
        assert_eq!(f.primary().map(|s| s.rows().len()), Some(2));
    }

    #[test]
    fn line_numbers_are_stable_across_a_header() {
        // The header occupies a line, so the row after it is line 2, and error messages
        // must reflect that.
        let f = SectionedFile::parse("===***A***===\r\n1,2\r\n");
        assert_eq!(f.sections()[0].rows(), &[(2, "1,2")]);
    }
}
