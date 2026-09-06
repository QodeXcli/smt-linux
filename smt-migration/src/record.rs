//! Field splitting and typed access, shared by every parser.
//!
//! The legacy format is comma-separated with three quirks that show up in the real
//! files and would each be a bug if ignored:
//!
//! - **Trailing commas.** Almost every row ends with a comma, e.g.
//!   `1,,,-534.04,-405.19,0,-15,50,False,False,运行,打开,校正,模板,12,`. The last field
//!   is empty and meaningful (its absence is not the same as a zero).
//! - **Empty fields carry meaning.** A blank name, a blank package, a blank coordinate
//!   are all "not set", distinct from `0`. Parsing a blank as `0.0` would place a feeder
//!   at the origin.
//! - **Chinese status words** (`运行` run, `打开` open, `校正` calibrate, `模板` template)
//!   sit in the middle of numeric rows and must be read as opaque strings, never numbers.

use core::fmt;
use core::num::{ParseFloatError, ParseIntError};

/// One comma-separated record, split into borrowed fields.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Fields<'a> {
    /// 1-based line number in the source file, for error messages.
    pub line: usize,
    fields: Vec<&'a str>,
}

/// Why a field could not be read.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FieldError {
    /// The requested column index does not exist in this record.
    Missing {
        /// The line the record came from.
        line: usize,
        /// The column asked for.
        column: usize,
        /// How many columns the record actually had.
        present: usize,
    },
    /// The field was present but empty, where a value was required.
    Empty {
        /// The line the record came from.
        line: usize,
        /// The column asked for.
        column: usize,
    },
    /// The field did not parse as the requested numeric type.
    NotANumber {
        /// The line the record came from.
        line: usize,
        /// The column asked for.
        column: usize,
        /// The text that failed to parse.
        value: String,
    },
}

impl fmt::Display for FieldError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FieldError::Missing { line, column, present } => {
                write!(f, "line {line}: column {column} is missing ({present} column(s) present)")
            }
            FieldError::Empty { line, column } => {
                write!(f, "line {line}: column {column} is empty but a value was required")
            }
            FieldError::NotANumber { line, column, value } => {
                write!(f, "line {line}: column {column} is not a number: {value:?}")
            }
        }
    }
}

impl<'a> Fields<'a> {
    /// Split a record into fields, keeping a trailing empty field if the line ends with
    /// a comma (it is meaningful) but not inventing one otherwise.
    #[must_use]
    pub fn split(line: usize, record: &'a str) -> Self {
        Fields { line, fields: record.split(',').collect() }
    }

    /// How many columns the record has.
    #[must_use]
    pub fn len(&self) -> usize {
        self.fields.len()
    }

    /// Whether the record has no columns.
    #[must_use]
    pub fn is_empty(&self) -> bool {
        self.fields.is_empty()
    }

    /// The raw text of a column, trimmed, or `None` if the column is absent.
    #[must_use]
    pub fn opt(&self, column: usize) -> Option<&'a str> {
        self.fields.get(column).map(|s| s.trim())
    }

    /// The raw text of a column, requiring it to be present (may still be empty).
    ///
    /// # Errors
    /// [`FieldError::Missing`] if the column index is out of range.
    pub fn text(&self, column: usize) -> Result<&'a str, FieldError> {
        self.opt(column).ok_or(FieldError::Missing {
            line: self.line,
            column,
            present: self.fields.len(),
        })
    }

    /// The text of a column, treating an empty field as "not set".
    #[must_use]
    pub fn text_opt(&self, column: usize) -> Option<&'a str> {
        match self.opt(column) {
            Some(s) if !s.is_empty() => Some(s),
            _ => None,
        }
    }

    /// A required `f64` column.
    ///
    /// # Errors
    /// [`FieldError::Missing`], [`FieldError::Empty`], or [`FieldError::NotANumber`].
    pub fn f64(&self, column: usize) -> Result<f64, FieldError> {
        let raw = self.text(column)?;
        if raw.is_empty() {
            return Err(FieldError::Empty { line: self.line, column });
        }
        raw.parse::<f64>().map_err(|e: ParseFloatError| {
            let _ = e;
            FieldError::NotANumber { line: self.line, column, value: raw.to_owned() }
        })
    }

    /// An optional `f64` column: `Ok(None)` when the field is empty.
    ///
    /// # Errors
    /// [`FieldError::NotANumber`] if a non-empty field does not parse.
    pub fn f64_opt(&self, column: usize) -> Result<Option<f64>, FieldError> {
        match self.text_opt(column) {
            None => Ok(None),
            Some(raw) => raw.parse::<f64>().map(Some).map_err(|_| FieldError::NotANumber {
                line: self.line,
                column,
                value: raw.to_owned(),
            }),
        }
    }

    /// A required `i64` column.
    ///
    /// # Errors
    /// [`FieldError::Missing`], [`FieldError::Empty`], or [`FieldError::NotANumber`].
    pub fn i64(&self, column: usize) -> Result<i64, FieldError> {
        let raw = self.text(column)?;
        if raw.is_empty() {
            return Err(FieldError::Empty { line: self.line, column });
        }
        raw.parse::<i64>().map_err(|e: ParseIntError| {
            let _ = e;
            FieldError::NotANumber { line: self.line, column, value: raw.to_owned() }
        })
    }

    /// An optional `i64` column.
    ///
    /// # Errors
    /// [`FieldError::NotANumber`] if a non-empty field does not parse.
    pub fn i64_opt(&self, column: usize) -> Result<Option<i64>, FieldError> {
        match self.text_opt(column) {
            None => Ok(None),
            Some(raw) => raw.parse::<i64>().map(Some).map_err(|_| FieldError::NotANumber {
                line: self.line,
                column,
                value: raw.to_owned(),
            }),
        }
    }

    /// A legacy boolean field: `True`/`False` (case-insensitive). An empty or absent
    /// field is `None`, distinct from `Some(false)`.
    #[must_use]
    pub fn bool_opt(&self, column: usize) -> Option<bool> {
        match self.text_opt(column)? {
            s if s.eq_ignore_ascii_case("true") => Some(true),
            s if s.eq_ignore_ascii_case("false") => Some(false),
            _ => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_trailing_comma_produces_a_meaningful_empty_last_field() {
        let f = Fields::split(1, "64,,,-24.98,65.28,0,-15,50,False,False,运行,打开,校正,模板,,");
        // 16 fields: the two trailing commas mean the last field is empty and present.
        assert_eq!(f.len(), 16);
        assert_eq!(f.text_opt(1), None, "an empty name is not set, not a value");
        assert_eq!(f.f64(3), Ok(-24.98));
        assert_eq!(f.text(10), Ok("运行"), "a Chinese status word is opaque text");
    }

    #[test]
    fn an_empty_coordinate_is_none_not_zero() {
        let f = Fields::split(2, "2#,,,,,,500,500");
        assert_eq!(f.f64_opt(3), Ok(None), "a blank coordinate must never read as 0.0");
        assert_eq!(f.f64(6), Ok(500.0));
    }

    #[test]
    fn a_missing_column_is_a_clear_error() {
        let f = Fields::split(5, "1,2,3");
        assert_eq!(f.text(9), Err(FieldError::Missing { line: 5, column: 9, present: 3 }));
    }

    #[test]
    fn a_bad_number_names_the_line_and_value() {
        let f = Fields::split(7, "1,abc");
        assert_eq!(
            f.f64(1),
            Err(FieldError::NotANumber { line: 7, column: 1, value: "abc".into() })
        );
    }

    #[test]
    fn legacy_booleans_parse_case_insensitively() {
        let f = Fields::split(1, "True,FALSE,false,");
        assert_eq!(f.bool_opt(0), Some(true));
        assert_eq!(f.bool_opt(1), Some(false));
        assert_eq!(f.bool_opt(2), Some(false));
        assert_eq!(f.bool_opt(3), None, "an empty bool is unknown, not false");
    }
}
