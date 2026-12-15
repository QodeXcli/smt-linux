//! Clarity module
//!
//! Compiles without opencv by default. Real Laplacian-based engine is available
//! behind the `opencv` feature.

#[cfg(feature = "opencv")]
mod engine;
#[cfg(feature = "opencv")]
mod proof;

#[cfg(feature = "opencv")]
pub use engine::ClarityEngine;
#[cfg(feature = "opencv")]
pub use proof::ClarityProof;

#[cfg(not(feature = "opencv"))]
pub struct ClarityEngine;

#[cfg(not(feature = "opencv"))]
impl ClarityEngine {
    pub fn new() -> Self {
        Self
    }

    pub fn score(&self, _image: &[u8]) -> f32 {
        0.0
    }
}
