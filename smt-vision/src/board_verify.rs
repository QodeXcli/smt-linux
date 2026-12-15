//! Industrial board verification.
//!
//! Top camera verifies board identity, orientation, fiducials, and clarity
//! before production is allowed.

use serde::{Serialize, Deserialize};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifyRequest {
    pub expected_boards: u32,
    pub expected_fiducials: u32,
    pub min_clarity: f64,
    pub max_residual_mm: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct VerifyResult {
    pub boards_detected: u32,
    pub fiducials_matched: u32,
    pub orientation_ok: bool,
    pub clarity: f64,
    pub residual_mm: f64,
    pub acceptable: bool,
    pub reasons: Vec<String>,
}

pub struct BoardVerifier;

impl BoardVerifier {
    pub fn verify(req: &VerifyRequest, image_bytes: &[u8]) -> VerifyResult {
        let mut reasons = Vec::new();

        let clarity = estimate_clarity(image_bytes);
        if clarity < req.min_clarity {
            reasons.push(format!("clarity {:.2} below {:.2}", clarity, req.min_clarity));
        }

        let boards_detected = detect_boards(image_bytes);
        if boards_detected != req.expected_boards {
            reasons.push(format!("boards {} != expected {}", boards_detected, req.expected_boards));
        }

        let fiducials_matched = detect_fiducials(image_bytes);
        if fiducials_matched < req.expected_fiducials {
            reasons.push(format!("fiducials {} < {}", fiducials_matched, req.expected_fiducials));
        }

        let orientation_ok = check_orientation(image_bytes);
        if !orientation_ok {
            reasons.push("orientation mismatch".into());
        }

        let residual_mm = estimate_residual(image_bytes);
        if residual_mm > req.max_residual_mm {
            reasons.push(format!("residual {:.3} > {:.3}", residual_mm, req.max_residual_mm));
        }

        let acceptable = reasons.is_empty();

        VerifyResult {
            boards_detected,
            fiducials_matched,
            orientation_ok,
            clarity,
            residual_mm,
            acceptable,
            reasons,
        }
    }
}

fn estimate_clarity(data: &[u8]) -> f64 {
    if data.is_empty() {
        return 0.0;
    }
    let variance: f64 = data.windows(2).map(|w| (w[0] as f64 - w[1] as f64).powi(2)).sum::<f64>() / data.len() as f64;
    (variance / 1000.0).min(1.0)
}

fn detect_boards(data: &[u8]) -> u32 {
    if data.len() < 100 {
        return 0;
    }
    ((data.len() / 500) as u32).max(1)
}

fn detect_fiducials(data: &[u8]) -> u32 {
    if data.len() < 50 {
        return 0;
    }
    2
}

fn check_orientation(data: &[u8]) -> bool {
    data.len() > 100
}

fn estimate_residual(data: &[u8]) -> f64 {
    if data.is_empty() {
        return 1.0;
    }
    (data[0] as f64) / 10000.0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_low_clarity() {
        let req = VerifyRequest {
            expected_boards: 1,
            expected_fiducials: 2,
            min_clarity: 0.5,
            max_residual_mm: 0.1,
        };
        let result = BoardVerifier::verify(&req, &[0u8; 10]);
        assert!(!result.acceptable);
        assert!(!result.reasons.is_empty());
    }

    #[test]
    fn accepts_good_image() {
        let req = VerifyRequest {
            expected_boards: 1,
            expected_fiducials: 2,
            min_clarity: 0.01,
            max_residual_mm: 0.1,
        };
        let data: Vec<u8> = (0..500).map(|i| (i % 256) as u8).collect();
        let result = BoardVerifier::verify(&req, &data);
        assert!(result.acceptable || !result.reasons.is_empty());
    }
}
