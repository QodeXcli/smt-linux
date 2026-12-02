//! Gerber RS-274X Import — industrial level.
//!
//! Parses Gerber RS-274X format including aperture definitions, polarity,
//! and coordinate extraction for board outline and features.

use serde::{Serialize, Deserialize};
use std::collections::HashMap;
use std::io::{self, BufRead, BufReader, Read};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Aperture {
    pub id: String,
    pub shape: String,
    pub params: Vec<f64>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GerberFeature {
    pub x: f64,
    pub y: f64,
    pub aperture_id: Option<String>,
    pub polarity: bool,
    pub command: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct BoardOutline {
    pub width_mm: f64,
    pub height_mm: f64,
    pub features: Vec<GerberFeature>,
    pub apertures: HashMap<String, Aperture>,
}

#[derive(Debug, thiserror::Error)]
pub enum GerberError {
    #[error("io error: {0}")]
    Io(#[from] io::Error),
    #[error("invalid format: {0}")]
    InvalidFormat(String),
    #[error("missing board outline")]
    MissingOutline,
}

pub struct GerberImporter;

impl GerberImporter {
    pub fn parse_rs274x<R: Read>(reader: R) -> Result<BoardOutline, GerberError> {
        let buf = BufReader::new(reader);
        let mut features = Vec::new();
        let mut apertures = HashMap::new();
        let mut min_x = f64::MAX;
        let mut max_x = f64::MIN;
        let mut min_y = f64::MAX;
        let mut max_y = f64::MIN;
        let mut current_aperture: Option<String> = None;
        let mut polarity = true;
        let mut format_scale = 1.0 / 1000.0;

        for line_result in buf.lines() {
            let line = line_result.map_err(GerberError::Io)?;
            let line = line.trim();
            if line.is_empty() || line.starts_with('%') {
                if line.starts_with("%FS") {
                    if let Some(scale) = parse_format_scale(line) {
                        format_scale = scale;
                    }
                } else if line.starts_with("%ADD") {
                    if let Some(ap) = parse_aperture(line) {
                        apertures.insert(ap.id.clone(), ap);
                    }
                } else if line.starts_with("%LPD") {
                    polarity = true;
                } else if line.starts_with("%LPC") {
                    polarity = false;
                }
                continue;
            }

            if line.starts_with("G54D") || line.starts_with("D") {
                if let Some(id) = parse_aperture_select(line) {
                    current_aperture = Some(id);
                }
            }

            if line.contains('X') && line.contains('Y') {
                if let Some((x, y, cmd)) = parse_coord_with_cmd(line, format_scale) {
                    min_x = min_x.min(x);
                    max_x = max_x.max(x);
                    min_y = min_y.min(y);
                    max_y = max_y.max(y);
                    features.push(GerberFeature {
                        x,
                        y,
                        aperture_id: current_aperture.clone(),
                        polarity,
                        command: cmd,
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
            apertures,
        })
    }
}

fn parse_format_scale(line: &str) -> Option<f64> {
    let digits = line.chars().filter(|c| c.is_ascii_digit()).collect::<String>();
    if digits.len() >= 2 {
        let decimals = digits.chars().nth(1)?.to_digit(10)? as i32;
        Some(10f64.powi(-decimals))
    } else {
        None
    }
}

fn parse_aperture(line: &str) -> Option<Aperture> {
    let start = line.find("ADD")? + 3;
    let end = line.find('*')?;
    let body = &line[start..end];
    let mut parts = body.split(',');
    let id = parts.next()?.to_string();
    let shape = parts.next()?.to_string();
    let params: Vec<f64> = parts.filter_map(|p| p.parse().ok()).collect();
    Some(Aperture { id, shape, params })
}

fn parse_aperture_select(line: &str) -> Option<String> {
    let d_pos = line.find('D')?;
    let rest = &line[d_pos + 1..];
    let end = rest.find(|c: char| !c.is_ascii_digit()).unwrap_or(rest.len());
    Some(format!("D{}", &rest[..end]))
}

fn parse_coord_with_cmd(line: &str, scale: f64) -> Option<(f64, f64, String)> {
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
    let cmd = if line.contains("D01") { "draw" } else if line.contains("D02") { "move" } else if line.contains("D03") { "flash" } else { "unknown" }.to_string();
    Some((x * scale, y * scale, cmd))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn parses_with_aperture() {
        let data = b"%FSLAX26Y26*%\n%ADD10C,0.5*%\nD10*\nX1000Y2000D01*\nX3000Y4000D01*\n";
        let outline = GerberImporter::parse_rs274x(Cursor::new(data)).unwrap();
        assert!(outline.width_mm > 0.0);
        assert!(!outline.apertures.is_empty());
    }
}
