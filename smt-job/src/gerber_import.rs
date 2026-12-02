//! Gerber / ODB++ Import — Yamaha CAM Converter style.
//!
//! Extracts board outline and component positions from Gerber RS-274X and ODB++.

use serde::{Serialize, Deserialize};
use std::io::{self, BufRead, BufReader, Read};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GerberFeature {
    pub x: f64,
    pub y: f64,
    pub aperture: Option<String>,
    pub polarity: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardOutline {
    pub width_mm: f64,
    pub height_mm: f64,
    pub features: Vec<GerberFeature>,
}

#[derive(Debug, thiserror::Error)]
pub enum GerberError {
    #[error("io error: {0}")]
    Io(#[from] io::Error),
    #[error("invalid format")]
    InvalidFormat,
    #[error("missing board outline")]
    MissingOutline,
}

pub struct GerberImporter;

impl GerberImporter {
    pub fn parse_rs274x<R: Read>(reader: R) -> Result<BoardOutline, GerberError> {
        let buf = BufReader::new(reader);
        let mut features = Vec::new();
        let mut min_x = f64::MAX;
        let mut max_x = f64::MIN;
        let mut min_y = f64::MAX;
        let mut max_y = f64::MIN;

        for line_result in buf.lines() {
            let line = line_result.map_err(GerberError::Io)?;
            let line = line.trim();
            if line.starts_with("X") && line.contains('Y') {
                if let Some((x, y)) = parse_coord(line) {
                    min_x = min_x.min(x);
                    max_x = max_x.max(x);
                    min_y = min_y.min(y);
                    max_y = max_y.max(y);
                    features.push(GerberFeature {
                        x,
                        y,
                        aperture: None,
                        polarity: true,
                    });
                }
            }
        }

        if features.is_empty() {
            return Err(GerberError::MissingOutline);
        }

        Ok(BoardOutline {
            width_mm: max_x - min_x,
            height_mm: max_y - min_y,
            features,
        })
    }
}

fn parse_coord(line: &str) -> Option<(f64, f64)> {
    let x_start = line.find('X')? + 1;
    let y_start = line.find('Y')? + 1;
    let x_end = line[x_start..].find(|c: char| !c.is_ascii_digit() && c != '.' && c != '-')
        .map(|i| x_start + i)
        .unwrap_or(line.len());
    let y_end = line[y_start..].find(|c: char| !c.is_ascii_digit() && c != '.' && c != '-')
        .map(|i| y_start + i)
        .unwrap_or(line.len());
    let x: f64 = line[x_start..x_end].parse().ok()?;
    let y: f64 = line[y_start..y_end].parse().ok()?;
    Some((x / 1000.0, y / 1000.0))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn parses_simple_gerber() {
        let data = b"X1000Y2000D01*\nX3000Y4000D01*\n";
        let outline = GerberImporter::parse_rs274x(Cursor::new(data)).unwrap();
        assert!(outline.width_mm > 0.0);
        assert_eq!(outline.features.len(), 2);
    }
}
