//! Shape matching module
//!
//! Compiles without opencv/Halcon by default. Real implementations remain in the
//! other files and are gated by the `opencv` feature.

#[cfg(feature = "opencv")]
mod evidence;
#[cfg(feature = "opencv")]
mod matcher;
#[cfg(feature = "opencv")]
mod model;
#[cfg(feature = "opencv")]
mod params;
#[cfg(feature = "opencv")]
mod real_matcher;
#[cfg(feature = "opencv")]
mod storage;

#[cfg(not(feature = "opencv"))]
pub struct ShapeMatcher;

#[cfg(not(feature = "opencv"))]
impl ShapeMatcher {
    pub fn new() -> Self {
        Self
    }

    pub fn match_score(&self, _image: &[u8]) -> f32 {
        0.0
    }
}
