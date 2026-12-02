//! Clarity module — stubbed for compilation
//! Full opencv-based implementation can be restored when the dependency is available.

pub struct ClarityEngine;

impl ClarityEngine {
    pub fn new() -> Self {
        Self
    }

    pub fn score(&self, _image: &[u8]) -> f32 {
        0.0 // stub
    }
}
