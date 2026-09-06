//! Shape-model matching, abstracted from Halcon.
//!
//! The legacy machine uses Halcon shape models (`mark.shm`, `lingdianmark.shm`,
//! `mbd.shm`, `fbd.shm`) to register fiducials and align components. The [`ShapeMatcher`]
//! trait is what the pipeline drives; the real implementation binds Halcon's
//! `find_shape_model` (see `crate::ffi`), and a mock serves the tests.
//!
//! What a match yields is a *pose* (position + angle) and a *score*. The pipeline turns
//! the pose into a placement correction and treats the score as the alignment confidence
//! — it does not itself decide whether the score is good enough (Axiom A2: that is a
//! policy the fault engine applies to the resulting `PerceptionProof`).

use crate::camera::FrameHandle;
use smt_contract::physical_parameter::Identifier;

/// A Halcon shape model, by the legacy filename it was trained as.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum ShapeModel {
    /// `mark.shm` — PCB fiducial mark.
    Mark,
    /// `lingdianmark.shm` — origin ("零点") mark.
    OriginMark,
    /// `mbd.shm` — component body, top view.
    ComponentBody,
    /// `fbd.shm` — component body, bottom view (on the nozzle).
    ComponentBottom,
}

impl ShapeModel {
    /// The legacy model filename.
    #[must_use]
    pub const fn filename(self) -> &'static str {
        match self {
            ShapeModel::Mark => "mark.shm",
            ShapeModel::OriginMark => "lingdianmark.shm",
            ShapeModel::ComponentBody => "mbd.shm",
            ShapeModel::ComponentBottom => "fbd.shm",
        }
    }

    /// As an [`Identifier`] for the evidence record.
    #[must_use]
    pub fn identifier(self) -> Identifier {
        Identifier(self.filename().to_owned())
    }
}

/// The pose Halcon found for a model in a frame.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Detection {
    /// Detected position in image coordinates, pixels (row/col mapped to x/y).
    pub position_px: (f64, f64),
    /// Detected orientation, degrees.
    pub angle_deg: f64,
    /// 1-sigma position uncertainty, pixels. From the matcher's own score/covariance;
    /// **not** an invented zero.
    pub sigma_px: (f64, f64),
    /// Match score in `[0.0, 1.0]`. This becomes the alignment confidence.
    pub score: f64,
}

/// The outcome of a match attempt.
#[derive(Debug, Clone, PartialEq)]
pub enum MatchOutcome {
    /// The model was found, with this pose.
    Found(Detection),
    /// The model was not found (no candidate above Halcon's own minimum score). This is
    /// not an error — it is a confidence of zero, which the pipeline reports honestly.
    NotFound,
    /// The matcher errored (bad model handle, image format), described.
    Error(String),
}

/// A shape matcher: run one model against one frame, expecting the feature near
/// `expected_px`.
pub trait ShapeMatcher {
    /// Find `model` in `frame`, seeded by the expected position (in pixels). The frame's
    /// pixels live in the camera/SDK buffer the implementation has access to; the handle
    /// identifies which.
    fn find(
        &mut self,
        model: ShapeModel,
        frame: FrameHandle,
        expected_px: (f64, f64),
    ) -> MatchOutcome;
}

#[cfg(test)]
pub use mock::MockMatcher;

#[cfg(test)]
mod mock {
    use super::{Detection, FrameHandle, MatchOutcome, ShapeMatcher, ShapeModel};

    /// A matcher that returns a scripted outcome, for tests.
    #[derive(Debug, Clone)]
    pub struct MockMatcher {
        /// The outcome every `find` call returns.
        pub outcome: MatchOutcome,
    }

    impl MockMatcher {
        /// A matcher that always finds a feature at `position_px`/`angle` with `score`.
        #[must_use]
        pub fn found(position_px: (f64, f64), angle_deg: f64, score: f64) -> Self {
            MockMatcher {
                outcome: MatchOutcome::Found(Detection {
                    position_px,
                    angle_deg,
                    sigma_px: (0.3, 0.3),
                    score,
                }),
            }
        }

        /// A matcher that never finds the feature.
        #[must_use]
        pub fn not_found() -> Self {
            MockMatcher { outcome: MatchOutcome::NotFound }
        }
    }

    impl ShapeMatcher for MockMatcher {
        fn find(&mut self, _: ShapeModel, _: FrameHandle, _: (f64, f64)) -> MatchOutcome {
            self.outcome.clone()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn model_filenames_match_the_legacy_report() {
        assert_eq!(ShapeModel::Mark.filename(), "mark.shm");
        assert_eq!(ShapeModel::ComponentBottom.filename(), "fbd.shm");
        assert_eq!(ShapeModel::Mark.identifier().as_str(), "mark.shm");
    }
}
