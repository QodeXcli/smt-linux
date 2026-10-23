//! Evidence and Placement Provenance (ARCH-SMT-3.1 §10, Axiom A7).
//!
//! > *A7 — evidence is a product feature. Every placement carries a Placement
//! > Provenance Record. Qualification is a first-class domain, not a spreadsheet
//! > after the fact.*
//!
//! The commercial claim this crate exists to support is not "it moves". It is that
//! every millimetre of motion, every correction and every stop is reconstructable
//! under a frozen profile and a frozen software build. A [`PlacementProvenanceRecord`]
//! is one placement's share of that claim.
//!
//! # Adaptations from the original document
//!
//! - `cycle_id` was an EtherCAT DC cycle identifier. There is no DC on this machine,
//!   so the record keys off [`CycleStamp`] (the host supervisory loop) plus a
//!   [`WallClock`] for the human-readable archive.
//! - **Measured position may be absent.** The original assumed CiA-402 drives
//!   reporting actual position every cycle. Here, an axis without feedback — possibly
//!   R, see [`crate::runtime_contract::AxisFeedback`] — has no measured position at
//!   all, and [`AxisSetpoint::measured`] is `None` rather than a copy of the commanded
//!   value. A record that echoed commanded into measured would be fabricated evidence.
//! - **Placement error is usually estimated, not measured.** This machine has an
//!   upward-looking component camera and a downward-looking fiducial camera; it has no
//!   post-placement inspection. The residual error after placement is therefore
//!   *inferred* from the pre-place alignment, not observed. [`ErrorSource`] records
//!   which, and no code may present an estimate as a measurement.
//!
//! # What makes a record valid
//!
//! [`PlacementProvenanceRecord::validate`] enforces the cross-field invariants that a
//! bag of `Option`s cannot: a correction is either applied or rejected but never both
//! and never neither; a placement that reports a result must not also report an
//! aborting fault; every axis that moved appears exactly once. An invalid record is
//! not written and the placement it describes does not count as qualified — which is
//! why [`crate::fault::FaultCode::EvidenceWriteFailure`] is a stopping fault.

use crate::fault::{FaultCode, FaultSubject};
use crate::physical_parameter::{AxisId, Identifier, Unit};
use crate::time::{CycleStamp, DurationNs, TimePoint, WallClock};
use core::fmt;
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;

/// A 32-byte content hash.
///
/// This crate never *computes* hashes — that needs a digest implementation and this
/// crate takes no such dependency (Axiom A0/A8). It carries them, compares them, and
/// renders them. The profile compiler and build system produce them.
///
/// # Serialised as hex, deliberately
///
/// The derived representation for a newtype over `[u8; 32]` is a 32-element array of
/// integers. That is unreadable in an archive a human is expected to audit, it is
/// four times the size, and it makes a hash in a stored record impossible to compare
/// against one printed by `sha256sum` without a conversion step. Evidence that cannot
/// be read is not evidence (Axiom A7), so this type serialises as its 64-character
/// hex string in both directions.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub struct ContentHash(pub [u8; 32]);

impl Serialize for ContentHash {
    fn serialize<S: serde::Serializer>(&self, serializer: S) -> Result<S::Ok, S::Error> {
        serializer.serialize_str(&self.to_string())
    }
}

impl<'de> Deserialize<'de> for ContentHash {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let text = <&str>::deserialize(deserializer)?;
        ContentHash::from_hex(text).map_err(|e| {
            serde::de::Error::custom(match e {
                HashParseError::WrongLength { got } => {
                    format!("content hash must be 64 hex characters, got {got}")
                }
                HashParseError::NotHex { byte } => {
                    format!("content hash contains a non-hex byte: {byte:#04x}")
                }
            })
        })
    }
}

impl ContentHash {
    /// The all-zero hash. Reserved as a sentinel meaning "not supplied", and rejected
    /// by [`PlacementProvenanceRecord::validate`] — a record hashed to zero is a record
    /// nobody hashed.
    pub const ZERO: ContentHash = ContentHash([0u8; 32]);

    /// Parse from 64 lowercase or uppercase hex characters.
    ///
    /// # Errors
    /// [`HashParseError`] if the length is wrong or a character is not hex.
    pub fn from_hex(s: &str) -> Result<Self, HashParseError> {
        let bytes = s.as_bytes();
        if bytes.len() != 64 {
            return Err(HashParseError::WrongLength { got: bytes.len() });
        }
        let mut out = [0u8; 32];
        for (i, slot) in out.iter_mut().enumerate() {
            let hi = bytes.get(i * 2).copied().ok_or(HashParseError::WrongLength { got: 0 })?;
            let lo = bytes.get(i * 2 + 1).copied().ok_or(HashParseError::WrongLength { got: 0 })?;
            *slot = (hex_nibble(hi)? << 4) | hex_nibble(lo)?;
        }
        Ok(ContentHash(out))
    }

    /// Whether this is the "not supplied" sentinel.
    #[must_use]
    pub fn is_zero(&self) -> bool {
        self.0.iter().all(|b| *b == 0)
    }
}

fn hex_nibble(c: u8) -> Result<u8, HashParseError> {
    match c {
        b'0'..=b'9' => Ok(c - b'0'),
        b'a'..=b'f' => Ok(c - b'a' + 10),
        b'A'..=b'F' => Ok(c - b'A' + 10),
        _ => Err(HashParseError::NotHex { byte: c }),
    }
}

impl fmt::Display for ContentHash {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for b in self.0 {
            write!(f, "{b:02x}")?;
        }
        Ok(())
    }
}

/// Why a hex hash would not parse.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum HashParseError {
    /// Not 64 characters.
    WrongLength {
        /// The length received.
        got: usize,
    },
    /// A non-hex character was present.
    NotHex {
        /// The offending byte.
        byte: u8,
    },
}

/// Hash of the software build that produced this placement.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct BuildHash(pub ContentHash);
/// Hash of the frozen machine profile in force.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct ProfileHash(pub ContentHash);
/// Hash of the hardware identity record (board serial, firmware build, drive models).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct HardwareIdentityHash(pub ContentHash);
/// Hash of the calibration artefact set in force.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub struct CalibrationHash(pub ContentHash);

/// The four hashes that pin a placement to a reproducible configuration.
///
/// Four distinct newtypes rather than four `ContentHash` fields: it is otherwise
/// entirely possible to write `profile_hash: build_hash` and have it compile, and that
/// bug would corrupt every record written afterwards while looking perfectly healthy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProvenanceIdentity {
    /// The software build.
    pub build: BuildHash,
    /// The frozen profile.
    pub profile: ProfileHash,
    /// The hardware identity.
    pub hardware: HardwareIdentityHash,
    /// The calibration set.
    pub calibration: CalibrationHash,
    /// The fault policy table fingerprint in force
    /// (see [`crate::fault::policy_table_fingerprint`]). Not a content hash: it is a
    /// 64-bit change-detection fingerprint, and pretending otherwise by widening it to
    /// 32 bytes would overstate what it proves.
    pub policy_fingerprint: u64,
}

/// Which placement this is: which board, which reference designator, which attempt.
#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct PlacementId {
    /// Serial or barcode of the PCB.
    pub board_serial: Identifier,
    /// Reference designator on the board, e.g. `"C14"`.
    pub designator: Identifier,
    /// Attempt number for this designator, starting at 1. A re-pick after a dropped
    /// component is attempt 2 and gets its own record; overwriting the first record
    /// would erase the drop.
    pub attempt: u16,
}

impl fmt::Display for PlacementId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}/{}#{}", self.board_serial, self.designator, self.attempt)
    }
}

/// One axis's commanded and (where available) measured position.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct AxisSetpoint {
    /// Which axis.
    pub axis: AxisId,
    /// What was commanded, in the axis's own unit.
    pub commanded: f64,
    /// What was measured, if the axis reports position.
    ///
    /// `None` means **no feedback exists**, not "no error". Never populate this by
    /// copying `commanded`; that turns an open-loop guess into fabricated evidence.
    pub measured: Option<f64>,
    /// The unit of both values. Redundant with [`AxisId::position_unit`] and stored
    /// anyway, so an archived record is self-describing without the reader needing
    /// this crate's version of the axis table.
    pub unit: Unit,
}

impl AxisSetpoint {
    /// Measured minus commanded, when measurable.
    #[must_use]
    pub fn deviation(&self) -> Option<f64> {
        self.measured.map(|m| m - self.commanded)
    }
}

/// The motion actually performed for this placement.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct MotionRecord {
    /// The place-position setpoints, one per axis involved. No axis may appear twice.
    pub setpoints: Vec<AxisSetpoint>,
    /// Where the part was picked from: the feeder slot number, 1-based, matching the
    /// legacy `fdsj.txt` numbering.
    pub feeder_slot: u8,
    /// The nozzle used, by its legacy number (501 / 503 / 505).
    pub nozzle: u16,
    /// How long the vacuum was held before the part was proven seated.
    pub vacuum_settle: DurationNs,
}

/// What the vision subsystem saw.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct VisionRecord {
    /// Camera frame identifier, from the Hikvision grab.
    pub frame_id: u64,
    /// Host monotonic time at which the camera was triggered.
    pub trigger_time: TimePoint,
    /// Time from trigger to a usable result. Part of the timing evidence: a
    /// correction computed from a frame that took too long describes where the part
    /// *was*, not where it is.
    pub trigger_to_result: DurationNs,
    /// Detected component centroid in image coordinates, pixels.
    pub centroid_px: (f64, f64),
    /// 1-sigma uncertainty of the centroid, pixels. Zero here is a claim that the
    /// matcher is exact, which it is not; populate from the matcher's own score.
    pub centroid_sigma_px: (f64, f64),
    /// Match confidence in `[0.0, 1.0]` from the Halcon shape model.
    pub confidence: f64,
    /// Which shape model was used (`mark.shm`, `lingdianmark.shm`, `mbd.shm`,
    /// `fbd.shm`). Recorded because swapping the model changes what the numbers mean.
    pub model: Identifier,
}

/// Why a camera frame was kept.
///
/// A closed set, so a review screen can group by it rather than parse free text, and so
/// "nobody said what this picture is of" is impossible to express.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub enum ImageKind {
    /// The part on the nozzle, upward camera — the shot a Juki or an ASM keeps for every
    /// pick, and the one an operator goes back to when a part was refused.
    PickVerify,
    /// The same shot for a part vision refused.
    PickReject,
    /// A board fiducial, downward camera.
    BoardFiducial,
    /// The board under the nozzle before release, downward camera.
    PrePlace,
    /// The same spot after release.
    ///
    /// ⚠ This machine has no post-placement inspection fitted, so a record carrying this
    /// kind means a camera was pointed at the spot afterwards — **not** that the
    /// placement was inspected or judged.
    PostPlace,
    /// A bare nozzle, upward camera: tip inspection or calibration.
    NozzleCheck,
    /// An operator pressed the button.
    Manual,
}

/// The scale a pixel measurement was converted with, and whether anyone verified it.
///
/// Carried rather than applied, because a micron figure computed from an unverified
/// scale is a number in an unverified unit. Keeping the scale inside the record is what
/// lets a later, measured run be told apart from an earlier, guessed one instead of the
/// two being silently averaged together.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct PixelScale {
    /// Microns per pixel at the imaging plane.
    pub microns_per_pixel: f64,
    /// ⚠ `false` on this machine today: the bottom camera's scale is an approximation
    /// nobody has measured against a target.
    pub verified: bool,
}

/// One archived camera frame, referenced by the hash of its own bytes.
///
/// The record names the image by [`ContentHash`]; the bytes live in a content-addressed
/// store outside this crate (Axiom A0/A8 — this crate performs no I/O and computes no
/// hashes). That indirection is the point: an image cannot be quietly substituted for
/// another one without the record ceasing to match, which is the difference between a
/// picture filed next to a placement and a picture that *is* evidence of it.
///
/// ⚠ An archived frame proves what the camera saw. It proves nothing about where the
/// part ended up — see [`ImageKind::PostPlace`].
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlacementImage {
    /// What the frame is of.
    pub kind: ImageKind,
    /// The hash of the stored bytes, which is also its name in the store.
    pub image: ContentHash,
    /// Frame width, pixels.
    pub width_px: u32,
    /// Frame height, pixels.
    pub height_px: u32,
    /// When the frame was grabbed.
    pub captured_at: TimePoint,
    /// The scale any pixel measurement from this frame was converted with. `None` for a
    /// frame nothing was measured from — which is honest, where a default scale would
    /// imply a measurement that was never made.
    pub scale: Option<PixelScale>,
}

/// A positional correction in machine coordinates.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct Correction {
    /// X correction, millimetres.
    pub dx_mm: f64,
    /// Y correction, millimetres.
    pub dy_mm: f64,
    /// Theta correction, degrees.
    pub dtheta_deg: f64,
}

/// Why a requested correction was not applied.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum CorrectionRejection {
    /// The correction exceeded the constraint engine's maximum.
    ExceededBound,
    /// The vision confidence behind it was below threshold.
    ConfidenceTooLow,
    /// The frame it came from was too old by the time it could be applied.
    FrameStale,
    /// Applying it would have taken an axis outside its workspace.
    WouldViolateWorkspace(AxisId),
    /// The vision correction path was quarantined.
    PathQuarantined,
}

/// What was requested, and what was done about it.
///
/// The invariant — exactly one of `applied` / `rejection` — is checked by
/// [`PlacementProvenanceRecord::validate`]. It is the difference between "we corrected
/// by 40 µm" and "we wanted to correct by 40 µm and silently did not".
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct CorrectionRecord {
    /// What the vision pipeline asked for.
    pub requested: Correction,
    /// What was actually applied, if it was.
    pub applied: Option<Correction>,
    /// Why it was not applied, if it was not.
    pub rejection: Option<CorrectionRejection>,
}

impl CorrectionRecord {
    /// A correction that was applied unchanged.
    #[must_use]
    pub const fn applied(correction: Correction) -> Self {
        CorrectionRecord { requested: correction, applied: Some(correction), rejection: None }
    }

    /// A correction that was requested and refused.
    #[must_use]
    pub const fn rejected(requested: Correction, rejection: CorrectionRejection) -> Self {
        CorrectionRecord { requested, applied: None, rejection: Some(rejection) }
    }
}

/// How the reported placement error was arrived at.
///
/// This machine has no post-placement inspection, so in normal production the answer
/// is [`ErrorSource::EstimatedFromPrePlaceVision`]. Recording that distinction is not
/// pedantry: an estimate and a measurement have different standing in a qualification
/// argument, and conflating them turns the evidence archive into marketing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum ErrorSource {
    /// Observed after placement by an inspection step. **No hardware on this machine
    /// produces this today.**
    PostPlaceMeasurement,
    /// Inferred from the pre-place alignment plus the applied correction. This is the
    /// normal case here.
    EstimatedFromPrePlaceVision,
    /// Not determined — e.g. the placement aborted before completion.
    NotDetermined,
}

/// Residual placement error, with its provenance.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct ResultError {
    /// X error, millimetres. `None` when [`ErrorSource::NotDetermined`].
    pub x_mm: Option<f64>,
    /// Y error, millimetres.
    pub y_mm: Option<f64>,
    /// Theta error, degrees.
    pub theta_deg: Option<f64>,
    /// Where these numbers come from.
    pub source: ErrorSource,
}

impl ResultError {
    /// An undetermined error, for an aborted placement.
    #[must_use]
    pub const fn not_determined() -> Self {
        ResultError { x_mm: None, y_mm: None, theta_deg: None, source: ErrorSource::NotDetermined }
    }
}

/// How the placement ended.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum PlacementOutcome {
    /// The component was placed.
    Placed,
    /// The attempt was abandoned because of a fault.
    Aborted {
        /// The fault that stopped it.
        code: FaultCode,
        /// What the fault was about.
        subject: FaultSubject,
    },
    /// The placement was deliberately not attempted (part not fitted, board panel
    /// position skipped). Recorded rather than omitted, so a missing component on a
    /// finished board can be explained.
    Skipped {
        /// Operator- or program-supplied reason.
        reason: Identifier,
    },
}

/// One placement's complete provenance record.
///
/// Fields are public because this is a data record whose whole purpose is to be
/// serialised and read; the integrity guarantee comes from
/// [`PlacementProvenanceRecord::validate`], which the evidence writer must call before
/// persisting, not from encapsulation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PlacementProvenanceRecord {
    /// Which placement.
    pub placement_id: PlacementId,
    /// What configuration produced it.
    pub identity: ProvenanceIdentity,
    /// The supervisory cycle in which the place occurred. Replaces the original
    /// document's EtherCAT `cycle_id`.
    pub cycle: CycleStamp,
    /// Wall-clock time, for the archive and for humans.
    pub at: WallClock,
    /// The motion performed.
    pub motion: MotionRecord,
    /// What vision saw. `None` only for a placement performed with no vision step at
    /// all, which must be a deliberate program choice rather than a vision failure —
    /// a vision failure is a fault and belongs in `outcome`.
    pub vision: Option<VisionRecord>,
    /// The correction requested and its disposition. `None` when `vision` is `None`.
    pub correction: Option<CorrectionRecord>,
    /// The faults active at the moment of placement, whether or not they aborted it.
    /// A placement completed while a warning was latched is a different fact from one
    /// completed cleanly, and the archive should be able to tell them apart.
    pub active_faults: BTreeSet<FaultCode>,
    /// How it ended.
    pub outcome: PlacementOutcome,
    /// The residual error and where the number came from.
    pub result_error: ResultError,
    /// The camera frames kept for this placement, referenced by content hash.
    ///
    /// Empty is a legitimate state and means no frame was archived — a machine running
    /// without image retention, or a placement with no vision step. It never means the
    /// image was lost: a frame that was captured and could not be stored is an
    /// [`FaultCode::EvidenceWriteFailure`], not an empty list.
    ///
    /// `#[serde(default)]` so records written before image retention existed still read
    /// back, rather than the archive becoming unreadable at the version boundary.
    #[serde(default)]
    pub images: Vec<PlacementImage>,
}

/// Ways a record can fail its integrity check.
///
/// Not `Eq`: [`EvidenceDefect::ConfidenceOutOfRange`] carries the offending `f64`, and
/// a float has no total equality. `PartialEq` is enough for assertions and comparison.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum EvidenceDefect {
    /// One of the identity hashes is the all-zero sentinel.
    UnhashedIdentity {
        /// Which one.
        field: IdentityField,
    },
    /// The same axis appears more than once in the motion record.
    DuplicateAxis(AxisId),
    /// No axes were recorded at all.
    NoMotionRecorded,
    /// A correction was recorded as both applied and rejected, or as neither.
    CorrectionDispositionAmbiguous,
    /// A correction record exists without a vision record to justify it, or vice versa.
    CorrectionVisionMismatch,
    /// A placement claims to have succeeded while reporting an aborting fault.
    OutcomeContradictsFaults,
    /// A completed placement reports [`ErrorSource::NotDetermined`], or an aborted one
    /// reports a determined error.
    ErrorSourceContradictsOutcome,
    /// An error component is present but not finite.
    NonFiniteError,
    /// Vision confidence outside `[0.0, 1.0]`.
    ConfidenceOutOfRange {
        /// The offending value.
        value: f64,
    },
    /// A centroid sigma is negative.
    NegativeSigma,
    /// The attempt counter is zero; attempts start at 1.
    ZeroAttempt,
    /// An archived image carries the all-zero hash, which names nothing.
    UnhashedImage {
        /// Which frame.
        kind: ImageKind,
    },
    /// The same bytes are claimed as two different frames of one placement.
    DuplicateImage {
        /// The hash claimed twice.
        image: ContentHash,
    },
    /// An image with a zero dimension: there is no such frame.
    EmptyImage {
        /// Which frame.
        kind: ImageKind,
    },
    /// A pixel scale that is not a positive, finite number of microns per pixel.
    NonFinitePixelScale {
        /// Which frame.
        kind: ImageKind,
    },
}

/// Which identity hash was missing.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum IdentityField {
    /// The software build hash.
    Build,
    /// The machine profile hash.
    Profile,
    /// The hardware identity hash.
    Hardware,
    /// The calibration set hash.
    Calibration,
}

impl PlacementProvenanceRecord {
    /// Check every cross-field invariant.
    ///
    /// The evidence writer must call this before persisting, and must raise
    /// [`FaultCode::EvidenceWriteFailure`] if it fails. A record that does not validate
    /// is worse than a missing one: it looks like evidence.
    ///
    /// # Errors
    /// The first [`EvidenceDefect`] found. Checks run in a fixed order so the same bad
    /// record always reports the same defect.
    pub fn validate(&self) -> Result<(), EvidenceDefect> {
        if self.placement_id.attempt == 0 {
            return Err(EvidenceDefect::ZeroAttempt);
        }

        // --- identity ------------------------------------------------------
        for (hash, field) in [
            (self.identity.build.0, IdentityField::Build),
            (self.identity.profile.0, IdentityField::Profile),
            (self.identity.hardware.0, IdentityField::Hardware),
            (self.identity.calibration.0, IdentityField::Calibration),
        ] {
            if hash.is_zero() {
                return Err(EvidenceDefect::UnhashedIdentity { field });
            }
        }

        // --- motion --------------------------------------------------------
        if self.motion.setpoints.is_empty() {
            return Err(EvidenceDefect::NoMotionRecorded);
        }
        let mut seen = BTreeSet::new();
        for sp in &self.motion.setpoints {
            if !seen.insert(sp.axis) {
                return Err(EvidenceDefect::DuplicateAxis(sp.axis));
            }
        }

        // --- vision and correction -----------------------------------------
        match (&self.vision, &self.correction) {
            (Some(vision), Some(correction)) => {
                if !(0.0..=1.0).contains(&vision.confidence) {
                    return Err(EvidenceDefect::ConfidenceOutOfRange { value: vision.confidence });
                }
                if vision.centroid_sigma_px.0 < 0.0 || vision.centroid_sigma_px.1 < 0.0 {
                    return Err(EvidenceDefect::NegativeSigma);
                }
                // Exactly one of applied / rejection.
                if correction.applied.is_some() == correction.rejection.is_some() {
                    return Err(EvidenceDefect::CorrectionDispositionAmbiguous);
                }
            }
            (None, None) => {}
            _ => return Err(EvidenceDefect::CorrectionVisionMismatch),
        }

        // --- archived images ------------------------------------------------
        // Checked before the outcome so a record whose evidence is unusable is reported
        // as that, rather than as whatever else is also wrong with it.
        let mut seen_images = BTreeSet::new();
        for img in &self.images {
            if img.image.is_zero() {
                return Err(EvidenceDefect::UnhashedImage { kind: img.kind });
            }
            if !seen_images.insert(img.image) {
                return Err(EvidenceDefect::DuplicateImage { image: img.image });
            }
            if img.width_px == 0 || img.height_px == 0 {
                return Err(EvidenceDefect::EmptyImage { kind: img.kind });
            }
            if let Some(scale) = img.scale {
                if !scale.microns_per_pixel.is_finite() || scale.microns_per_pixel <= 0.0 {
                    return Err(EvidenceDefect::NonFinitePixelScale { kind: img.kind });
                }
            }
        }

        // --- outcome vs. faults --------------------------------------------
        match &self.outcome {
            PlacementOutcome::Placed => {
                if self.result_error.source == ErrorSource::NotDetermined {
                    return Err(EvidenceDefect::ErrorSourceContradictsOutcome);
                }
            }
            PlacementOutcome::Aborted { code, .. } => {
                if !self.active_faults.contains(code) {
                    return Err(EvidenceDefect::OutcomeContradictsFaults);
                }
                if self.result_error.source != ErrorSource::NotDetermined {
                    return Err(EvidenceDefect::ErrorSourceContradictsOutcome);
                }
            }
            PlacementOutcome::Skipped { .. } => {
                if self.result_error.source != ErrorSource::NotDetermined {
                    return Err(EvidenceDefect::ErrorSourceContradictsOutcome);
                }
            }
        }

        // --- error values ---------------------------------------------------
        for component in
            [self.result_error.x_mm, self.result_error.y_mm, self.result_error.theta_deg]
        {
            if component.is_some_and(|v| !v.is_finite()) {
                return Err(EvidenceDefect::NonFiniteError);
            }
        }

        Ok(())
    }

    /// Whether this record describes a placement that may be counted as qualified:
    /// it validates, it was placed, and no fault was active while it happened.
    ///
    /// Deliberately strict. A placement performed with a latched warning is
    /// reconstructable and defensible, but it is not the same as a clean one, and the
    /// yield figure a customer is shown should say which it is counting.
    #[must_use]
    pub fn is_clean_placement(&self) -> bool {
        self.validate().is_ok()
            && matches!(self.outcome, PlacementOutcome::Placed)
            && self.active_faults.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hash(byte: u8) -> ContentHash {
        ContentHash([byte; 32])
    }

    fn identity() -> ProvenanceIdentity {
        ProvenanceIdentity {
            build: BuildHash(hash(1)),
            profile: ProfileHash(hash(2)),
            hardware: HardwareIdentityHash(hash(3)),
            calibration: CalibrationHash(hash(4)),
            policy_fingerprint: 0xdead_beef,
        }
    }

    fn record() -> PlacementProvenanceRecord {
        PlacementProvenanceRecord {
            placement_id: PlacementId {
                board_serial: Identifier("PCB-0001".into()),
                designator: Identifier("C14".into()),
                attempt: 1,
            },
            identity: identity(),
            cycle: CycleStamp(12_345),
            at: WallClock::from_unix_millis(1_700_000_000_000),
            motion: MotionRecord {
                setpoints: vec![
                    AxisSetpoint {
                        axis: AxisId::X,
                        commanded: -120.5,
                        measured: Some(-120.498),
                        unit: Unit::Millimeter,
                    },
                    AxisSetpoint {
                        axis: AxisId::Y,
                        commanded: -240.25,
                        measured: Some(-240.251),
                        unit: Unit::Millimeter,
                    },
                    AxisSetpoint {
                        axis: AxisId::R,
                        commanded: 90.0,
                        // Open loop: no measurement exists. Not zero, not a copy.
                        measured: None,
                        unit: Unit::Degree,
                    },
                ],
                feeder_slot: 3,
                nozzle: 503,
                vacuum_settle: DurationNs::from_millis(300),
            },
            vision: Some(VisionRecord {
                frame_id: 900_112,
                trigger_time: TimePoint::from_nanos(5_000_000_000),
                trigger_to_result: DurationNs::from_millis(18),
                centroid_px: (640.2, 480.7),
                centroid_sigma_px: (0.4, 0.35),
                confidence: 0.96,
                model: Identifier("mbd.shm".into()),
            }),
            correction: Some(CorrectionRecord::applied(Correction {
                dx_mm: 0.021,
                dy_mm: -0.014,
                dtheta_deg: 0.3,
            })),
            active_faults: BTreeSet::new(),
            outcome: PlacementOutcome::Placed,
            result_error: ResultError {
                x_mm: Some(0.004),
                y_mm: Some(-0.002),
                theta_deg: Some(0.05),
                source: ErrorSource::EstimatedFromPrePlaceVision,
            },
            images: vec![PlacementImage {
                kind: ImageKind::PickVerify,
                image: hash(9),
                width_px: 1280,
                height_px: 1024,
                captured_at: TimePoint::from_nanos(5_000_000_000),
                // ⚠ The bottom camera's scale is an approximation on this machine.
                scale: Some(PixelScale { microns_per_pixel: 3.75, verified: false }),
            }],
        }
    }

    #[test]
    fn a_complete_record_validates() {
        assert_eq!(record().validate(), Ok(()));
        assert!(record().is_clean_placement());
    }

    #[test]
    fn an_unhashed_identity_is_not_evidence() {
        let mut r = record();
        r.identity.profile = ProfileHash(ContentHash::ZERO);
        assert_eq!(
            r.validate(),
            Err(EvidenceDefect::UnhashedIdentity { field: IdentityField::Profile })
        );
    }

    #[test]
    fn a_correction_must_be_either_applied_or_rejected_never_both_or_neither() {
        let mut r = record();
        r.correction = Some(CorrectionRecord {
            requested: Correction { dx_mm: 0.1, dy_mm: 0.0, dtheta_deg: 0.0 },
            applied: Some(Correction { dx_mm: 0.1, dy_mm: 0.0, dtheta_deg: 0.0 }),
            rejection: Some(CorrectionRejection::ExceededBound),
        });
        assert_eq!(r.validate(), Err(EvidenceDefect::CorrectionDispositionAmbiguous));

        let mut r = record();
        r.correction = Some(CorrectionRecord {
            requested: Correction { dx_mm: 0.1, dy_mm: 0.0, dtheta_deg: 0.0 },
            applied: None,
            rejection: None,
        });
        assert_eq!(r.validate(), Err(EvidenceDefect::CorrectionDispositionAmbiguous));
    }

    #[test]
    fn a_rejected_correction_is_recorded_not_dropped() {
        let mut r = record();
        r.correction = Some(CorrectionRecord::rejected(
            Correction { dx_mm: 3.0, dy_mm: 0.0, dtheta_deg: 0.0 },
            CorrectionRejection::ExceededBound,
        ));
        assert_eq!(r.validate(), Ok(()));
        let c = r.correction.expect("present");
        assert_eq!(c.requested.dx_mm, 3.0);
        assert_eq!(c.rejection, Some(CorrectionRejection::ExceededBound));
    }

    #[test]
    fn a_correction_without_vision_is_a_defect() {
        let mut r = record();
        r.vision = None;
        assert_eq!(r.validate(), Err(EvidenceDefect::CorrectionVisionMismatch));
    }

    #[test]
    fn an_abort_must_name_a_fault_that_was_actually_active() {
        let mut r = record();
        r.outcome = PlacementOutcome::Aborted {
            code: FaultCode::VacuumDrop,
            subject: FaultSubject::Machine,
        };
        r.result_error = ResultError::not_determined();
        assert_eq!(r.validate(), Err(EvidenceDefect::OutcomeContradictsFaults));

        r.active_faults.insert(FaultCode::VacuumDrop);
        assert_eq!(r.validate(), Ok(()));
        assert!(!r.is_clean_placement());
    }

    #[test]
    fn a_completed_placement_may_not_claim_an_undetermined_error() {
        let mut r = record();
        r.result_error = ResultError::not_determined();
        assert_eq!(r.validate(), Err(EvidenceDefect::ErrorSourceContradictsOutcome));
    }

    #[test]
    fn an_open_loop_axis_records_no_measurement_rather_than_a_fake_one() {
        let r = record();
        let rot = r.motion.setpoints.iter().find(|s| s.axis == AxisId::R).expect("R setpoint");
        assert_eq!(rot.measured, None);
        assert_eq!(rot.deviation(), None, "unknown deviation must not read as zero");

        let x = r.motion.setpoints.iter().find(|s| s.axis == AxisId::X).expect("X setpoint");
        assert!(x.deviation().is_some_and(|d| d.abs() > 0.0));
    }

    #[test]
    fn placement_error_declares_that_it_is_an_estimate() {
        // This machine has no post-placement inspection, so a record claiming a
        // measured error would be claiming hardware that does not exist.
        assert_eq!(record().result_error.source, ErrorSource::EstimatedFromPrePlaceVision);
    }

    #[test]
    fn duplicate_axes_are_rejected() {
        let mut r = record();
        r.motion.setpoints.push(AxisSetpoint {
            axis: AxisId::X,
            commanded: 0.0,
            measured: None,
            unit: Unit::Millimeter,
        });
        assert_eq!(r.validate(), Err(EvidenceDefect::DuplicateAxis(AxisId::X)));
    }

    #[test]
    fn out_of_range_confidence_and_negative_sigma_are_rejected() {
        let mut r = record();
        if let Some(v) = &mut r.vision {
            v.confidence = 1.4;
        }
        assert!(matches!(r.validate(), Err(EvidenceDefect::ConfidenceOutOfRange { .. })));

        let mut r = record();
        if let Some(v) = &mut r.vision {
            v.centroid_sigma_px = (-0.1, 0.2);
        }
        assert_eq!(r.validate(), Err(EvidenceDefect::NegativeSigma));
    }

    #[test]
    fn non_finite_errors_are_rejected() {
        let mut r = record();
        r.result_error.x_mm = Some(f64::NAN);
        assert_eq!(r.validate(), Err(EvidenceDefect::NonFiniteError));
    }

    #[test]
    fn a_repick_is_a_new_attempt_not_an_overwrite() {
        let mut r = record();
        r.placement_id.attempt = 2;
        assert_eq!(r.validate(), Ok(()));
        r.placement_id.attempt = 0;
        assert_eq!(r.validate(), Err(EvidenceDefect::ZeroAttempt));
    }

    #[test]
    fn hashes_serialise_as_readable_hex() {
        let h = hash(0xab);
        let json = serde_json::to_string(&h).expect("serialises");
        assert_eq!(json, format!("\"{}\"", "ab".repeat(32)));
        let back: ContentHash = serde_json::from_str(&json).expect("round trips");
        assert_eq!(back, h);
    }

    #[test]
    fn a_malformed_hash_is_rejected_by_the_deserialiser() {
        assert!(serde_json::from_str::<ContentHash>("\"nope\"").is_err());
        assert!(serde_json::from_str::<ContentHash>("[1,2,3]").is_err());
    }

    #[test]
    fn hashes_round_trip_through_hex() {
        let h = hash(0xab);
        let s = h.to_string();
        assert_eq!(s.len(), 64);
        assert_eq!(ContentHash::from_hex(&s), Ok(h));
        assert_eq!(ContentHash::from_hex("zz"), Err(HashParseError::WrongLength { got: 2 }));
        let bad = "g".repeat(64);
        assert_eq!(ContentHash::from_hex(&bad), Err(HashParseError::NotHex { byte: b'g' }));
    }

    #[test]
    fn a_placement_made_with_a_latched_warning_is_not_counted_as_clean() {
        let mut r = record();
        r.active_faults.insert(FaultCode::FrameCorrupt);
        assert_eq!(r.validate(), Ok(()), "it is still a valid, reconstructable record");
        assert!(!r.is_clean_placement(), "but it must not be counted as a clean placement");
    }

    #[test]
    fn a_placement_with_no_archived_image_is_a_valid_record() {
        // Image retention is a machine setting, not a requirement of the record. Empty
        // means "nothing was kept", and it must never be confused with "it was lost" -
        // a frame that could not be stored is EvidenceWriteFailure instead.
        let mut r = record();
        r.images.clear();
        assert_eq!(r.validate(), Ok(()));
    }

    #[test]
    fn an_image_named_by_the_all_zero_hash_names_nothing() {
        let mut r = record();
        if let Some(img) = r.images.first_mut() {
            img.image = ContentHash([0u8; 32]);
        }
        assert_eq!(
            r.validate(),
            Err(EvidenceDefect::UnhashedImage { kind: ImageKind::PickVerify })
        );
    }

    #[test]
    fn the_same_bytes_cannot_be_two_different_frames_of_one_placement() {
        let mut r = record();
        let first = r.images.first().expect("the fixture archives one frame").clone();
        r.images.push(PlacementImage { kind: ImageKind::PrePlace, ..first });
        assert_eq!(r.validate(), Err(EvidenceDefect::DuplicateImage { image: hash(9) }));
    }

    #[test]
    fn two_different_frames_of_one_placement_are_fine() {
        let mut r = record();
        let first = r.images.first().expect("the fixture archives one frame").clone();
        r.images.push(PlacementImage { kind: ImageKind::PrePlace, image: hash(10), ..first });
        assert_eq!(r.validate(), Ok(()));
    }

    #[test]
    fn a_frame_with_no_pixels_in_it_is_refused() {
        let mut r = record();
        if let Some(img) = r.images.first_mut() {
            img.height_px = 0;
        }
        assert_eq!(r.validate(), Err(EvidenceDefect::EmptyImage { kind: ImageKind::PickVerify }));
    }

    #[test]
    fn a_pixel_scale_that_is_not_a_scale_is_refused() {
        for bad in [0.0, -3.75, f64::NAN, f64::INFINITY] {
            let mut r = record();
            if let Some(img) = r.images.first_mut() {
                img.scale = Some(PixelScale { microns_per_pixel: bad, verified: false });
            }
            assert_eq!(
                r.validate(),
                Err(EvidenceDefect::NonFinitePixelScale { kind: ImageKind::PickVerify }),
                "{bad} is not a scale"
            );
        }
    }

    #[test]
    fn a_frame_nothing_was_measured_from_carries_no_scale_rather_than_a_default() {
        // ⚠ A default scale on an unmeasured frame would imply a measurement nobody made.
        let mut r = record();
        if let Some(img) = r.images.first_mut() {
            img.kind = ImageKind::Manual;
            img.scale = None;
        }
        assert_eq!(r.validate(), Ok(()));
    }

    #[test]
    fn the_scale_a_measurement_used_travels_with_the_record() {
        // So a later, verified run can be told apart from this one instead of the two
        // being averaged together.
        let r = record();
        let scale = r
            .images
            .first()
            .expect("the fixture archives one frame")
            .scale
            .expect("the pick shot was measured from");
        assert!(!scale.verified, "⚠ nobody has measured this machine's pixel scale");
        assert!((scale.microns_per_pixel - 3.75).abs() < 1e-12);
    }

    #[test]
    fn a_record_written_before_image_retention_existed_still_reads_back() {
        // The archive must not become unreadable at a version boundary.
        let r = record();
        let mut value: serde_json::Value = serde_json::to_value(&r).expect("record serialises");
        value.as_object_mut().expect("object").remove("images");
        // Back through text rather than from_value: ContentHash deserialises from a
        // borrowed string, which a Value cannot provide. Text is also what the archive
        // on disk actually holds, so this is the path a real old record takes.
        let older = value.to_string();
        let back: PlacementProvenanceRecord =
            serde_json::from_str(&older).expect("an older record still deserialises");
        assert!(back.images.is_empty());
        assert_eq!(back.validate(), Ok(()));
    }
}
