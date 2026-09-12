//! Axiom A6: physical truth is typed.
//!
//! Every physical scalar carries its envelope: value, unit, bounds, uncertainty,
//! source, and the validation verdict that says whether anyone has actually checked
//! it. Identifiers and hashes are NOT physical scalars and must not use this type —
//! see [`Identifier`] and [`crate::profile::CalibrationArtifact`] for those.
//!
//! Section 9 of ARCH-SMT-3.1 names four parameter kinds. All four live here:
//!
//! | Kind                     | Has envelope | Example                                  |
//! |--------------------------|--------------|------------------------------------------|
//! | [`PhysicalParameter`]    | yes          | feeder slot 1 X = -534.04 mm             |
//! | [`DerivedParameter`]     | yes, plus provenance of the derivation | nozzle-corrected pick X |
//! | [`StructuralParameter`]  | range/enum only | feeder slot count = 12                |
//! | [`Identifier`]           | none         | firmware build hash, nozzle part number  |
//!
//! The reason for the split is Axiom A6's second sentence, which is the one people
//! skip: *identifiers and hashes are not physical scalars*. A hash has no unit, no
//! uncertainty and no meaningful min/max, and forcing it into an envelope type
//! invites code that interpolates or averages it.

use core::fmt;
use serde::{Deserialize, Serialize};

/// The unit of a physical scalar. There is no dimensionless variant on purpose: a
/// dimensionless quantity is either a [`StructuralParameter`] (a count) or a ratio
/// that should say what it is a ratio of.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum Unit {
    /// Linear position or offset.
    Millimeter,
    /// Angle. This machine's R axis is specified 0..360 degrees, not radians.
    Degree,
    /// Linear velocity.
    MillimeterPerSecond,
    /// Linear acceleration.
    MillimeterPerSecondSquared,
    /// Time interval, as used by pick/purge delays.
    Millisecond,
    /// Raw ADC count from the vacuum pressure sensor. Deliberately NOT converted to
    /// pressure: the legacy machine's threshold (`gdsj.txt`: 156 nominal, 150 trip)
    /// is expressed in counts, and no calibration curve from counts to kPa exists.
    /// Inventing one would be fabricating physical truth.
    AdcCount,
    /// Force, for nozzle placement force once that sensor exists. Not currently
    /// produced by any sensor on this machine.
    Newton,
    /// Millimetres per pixel, the camera scale factor from `xjsj.txt`.
    MillimeterPerPixel,
    /// Image-plane distance.
    Pixel,
    /// Motor pulses per millimetre — the `脉冲当量` ("pulse equivalent") of a linear
    /// axis. This is the factor the machine's own controllers convert with, so it is
    /// physical truth about the drive train, not a host-side convenience.
    PulsePerMillimeter,
    /// Motor pulses per degree of rotation. The legacy file states pulses per full
    /// revolution; the division by 360 belongs to the reader, not to this unit.
    PulsePerDegree,
}

impl Unit {
    /// Short symbol for logs and operator-facing display.
    #[must_use]
    pub const fn symbol(self) -> &'static str {
        match self {
            Unit::Millimeter => "mm",
            Unit::Degree => "deg",
            Unit::MillimeterPerSecond => "mm/s",
            Unit::MillimeterPerSecondSquared => "mm/s^2",
            Unit::Millisecond => "ms",
            Unit::AdcCount => "adc",
            Unit::Newton => "N",
            Unit::MillimeterPerPixel => "mm/px",
            Unit::Pixel => "px",
            Unit::PulsePerMillimeter => "pulse/mm",
            Unit::PulsePerDegree => "pulse/deg",
        }
    }
}

impl fmt::Display for Unit {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.symbol())
    }
}

/// Where a value came from. This is evidence-lite; the full Placement Provenance
/// Record (see [`crate::evidence`]) is the per-placement version of this idea.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ParameterSource {
    /// Extracted from the legacy machine's tuned parameter files (`fdsj.txt`,
    /// `pbsj.txt`, `xjsj.txt`, …) during migration. Carries the legacy field name
    /// for traceability back to the file and line it came from.
    MigratedLegacyCalibration {
        /// Legacy file plus field, e.g. `"fdsj.txt:slot1.x"`.
        legacy_field: String,
    },
    /// Measured live during a calibration routine on the new firmware/software.
    MeasuredCalibration,
    /// A nominal value from a datasheet or nameplate, not independently verified.
    Nameplate,
    /// Computed from other parameters rather than measured. The derivation itself
    /// must be recorded in a [`DerivedParameter`]; this variant exists so a plain
    /// `PhysicalParameter` can never masquerade as a measurement.
    Computed,
    /// A value chosen by an engineer with no measurement behind it yet. This is an
    /// honest placeholder, and [`ValidationState::Unvalidated`] is its only legal
    /// validation state.
    EngineeringEstimate {
        /// Why this number and not another. Free text, but required.
        rationale: String,
    },
}

/// Whether anyone has actually checked this value against the machine.
///
/// The default is [`ValidationState::Unvalidated`], and the profile compiler refuses
/// to freeze a profile containing unvalidated values for any parameter the motion
/// path depends on. "Nobody has checked this" is a state the type system carries, not
/// a comment someone forgets to update.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ValidationState {
    /// No verification has been performed against the physical machine.
    Unvalidated,
    /// Verified against the machine at the given wall-clock time, by the named party.
    Validated {
        /// Operator or procedure that performed the verification.
        by: String,
        /// UTC milliseconds at which verification completed.
        at_unix_millis: i64,
    },
    /// Verification was attempted and the value did not hold.
    Rejected {
        /// Why the value failed.
        reason: String,
    },
}

/// Reasons a [`PhysicalParameter`] cannot be constructed.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ParameterError {
    /// `min > max`: the envelope is inside out.
    InvertedEnvelope,
    /// `value` lies outside `[min, max]`.
    ValueOutOfEnvelope,
    /// `uncertainty` is negative, or not finite.
    InvalidUncertainty,
    /// One of the scalars is NaN or infinite. Physical truth is finite.
    NonFiniteScalar,
    /// An [`ParameterSource::EngineeringEstimate`] was paired with a
    /// [`ValidationState::Validated`]. An estimate that has been validated is a
    /// measurement, and should say so.
    EstimateCannotBeValidated,
}

impl fmt::Display for ParameterError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let s = match self {
            ParameterError::InvertedEnvelope => "min is greater than max",
            ParameterError::ValueOutOfEnvelope => "value lies outside [min, max]",
            ParameterError::InvalidUncertainty => "uncertainty is negative or non-finite",
            ParameterError::NonFiniteScalar => "a scalar is NaN or infinite",
            ParameterError::EstimateCannotBeValidated => {
                "an engineering estimate cannot carry a Validated state"
            }
        };
        f.write_str(s)
    }
}

/// A typed physical scalar with its full envelope.
///
/// Fields are private and the only constructor is [`PhysicalParameter::new`], which
/// validates the envelope. That is the whole point: there must be no way to
/// materialise a parameter whose value is outside its own declared bounds, because
/// downstream code is entitled to assume `min <= value <= max` without re-checking.
///
/// `T` is `f64` throughout this crate. It is generic only so that a future
/// integer-valued envelope (step counts, ADC counts) can reuse the shape without a
/// second type; [`Scalar`] is the bound that makes the validation total.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PhysicalParameter<T> {
    value: T,
    unit: Unit,
    min: T,
    max: T,
    uncertainty: T,
    source: ParameterSource,
    validation: ValidationState,
}

/// The numeric operations `PhysicalParameter` needs in order to validate itself.
///
/// Implemented for `f64` and `i64`. Kept minimal on purpose — a contract type should
/// not acquire arithmetic it does not need.
pub trait Scalar: Copy + PartialOrd {
    /// Whether the value is a real, finite number. Always `true` for integers.
    fn is_finite_scalar(self) -> bool;
    /// The additive identity, used to reject negative uncertainty.
    fn zero() -> Self;
}

impl Scalar for f64 {
    fn is_finite_scalar(self) -> bool {
        f64::is_finite(self)
    }
    fn zero() -> Self {
        0.0
    }
}

impl Scalar for i64 {
    fn is_finite_scalar(self) -> bool {
        true
    }
    fn zero() -> Self {
        0
    }
}

impl<T: Scalar> PhysicalParameter<T> {
    /// Construct a validated physical parameter.
    ///
    /// # Errors
    /// Returns [`ParameterError`] if the envelope is inconsistent, the value falls
    /// outside it, the uncertainty is negative or non-finite, any scalar is NaN or
    /// infinite, or an engineering estimate claims to be validated.
    pub fn new(
        value: T,
        unit: Unit,
        min: T,
        max: T,
        uncertainty: T,
        source: ParameterSource,
        validation: ValidationState,
    ) -> Result<Self, ParameterError> {
        if !value.is_finite_scalar()
            || !min.is_finite_scalar()
            || !max.is_finite_scalar()
            || !uncertainty.is_finite_scalar()
        {
            return Err(ParameterError::NonFiniteScalar);
        }
        if min > max {
            return Err(ParameterError::InvertedEnvelope);
        }
        if value < min || value > max {
            return Err(ParameterError::ValueOutOfEnvelope);
        }
        if uncertainty < T::zero() {
            return Err(ParameterError::InvalidUncertainty);
        }
        if matches!(source, ParameterSource::EngineeringEstimate { .. })
            && matches!(validation, ValidationState::Validated { .. })
        {
            return Err(ParameterError::EstimateCannotBeValidated);
        }
        Ok(PhysicalParameter { value, unit, min, max, uncertainty, source, validation })
    }

    /// The measured or declared value. Guaranteed to satisfy `min <= value <= max`.
    #[must_use]
    pub fn value(&self) -> T {
        self.value
    }
    /// The unit of `value`, `min`, `max` and `uncertainty`.
    #[must_use]
    pub fn unit(&self) -> Unit {
        self.unit
    }
    /// Lower bound of the admissible envelope, inclusive.
    #[must_use]
    pub fn min(&self) -> T {
        self.min
    }
    /// Upper bound of the admissible envelope, inclusive.
    #[must_use]
    pub fn max(&self) -> T {
        self.max
    }
    /// 1-sigma uncertainty, in the same unit as `value`.
    ///
    /// Zero is a *claim*, not a default. A migrated legacy value whose uncertainty
    /// nobody ever measured should carry the legacy file's own resolution as its
    /// uncertainty (see [`crate::migration`]), not zero.
    #[must_use]
    pub fn uncertainty(&self) -> T {
        self.uncertainty
    }
    /// Where the value came from.
    #[must_use]
    pub fn source(&self) -> &ParameterSource {
        &self.source
    }
    /// Whether anyone has checked the value against the machine.
    #[must_use]
    pub fn validation(&self) -> &ValidationState {
        &self.validation
    }

    /// Whether this parameter is fit to be frozen into a production profile:
    /// validated, and not an unbacked engineering estimate.
    #[must_use]
    pub fn is_production_grade(&self) -> bool {
        matches!(self.validation, ValidationState::Validated { .. })
    }

    /// Whether `candidate` lies inside this parameter's declared envelope. Used by
    /// the constraint engine to check a commanded setpoint against a limit
    /// parameter without unwrapping the envelope by hand at each call site.
    #[must_use]
    pub fn envelope_contains(&self, candidate: T) -> bool {
        candidate >= self.min && candidate <= self.max
    }
}

impl PhysicalParameter<f64> {
    /// Convenience constructor for a legacy-migrated millimetre value.
    ///
    /// `uncertainty` must be supplied explicitly — there is no default, because the
    /// resolution of the legacy text files is a real, knowable quantity (two decimal
    /// places on positions) and guessing it silently would be exactly the kind of
    /// fabricated precision Axiom A6 exists to prevent.
    ///
    /// # Errors
    /// As [`PhysicalParameter::new`].
    pub fn migrated_mm(
        value: f64,
        min: f64,
        max: f64,
        uncertainty: f64,
        legacy_field: &str,
    ) -> Result<Self, ParameterError> {
        PhysicalParameter::new(
            value,
            Unit::Millimeter,
            min,
            max,
            uncertainty,
            ParameterSource::MigratedLegacyCalibration { legacy_field: legacy_field.to_owned() },
            ValidationState::Unvalidated,
        )
    }
}

/// A value computed from other parameters rather than measured.
///
/// Keeping this distinct from [`PhysicalParameter`] means the evidence record can
/// answer "was this number measured or inferred?" without ambiguity, and the profile
/// compiler can refuse to accept a derived value whose inputs are themselves
/// unvalidated.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct DerivedParameter<T> {
    /// The computed result, with its own envelope.
    pub result: PhysicalParameter<T>,
    /// Human-readable description of the computation, e.g.
    /// `"feeder.slot1.x + nozzle503.offset_x"`.
    pub derivation: String,
    /// Identifiers of the parameters this was derived from, so the dependency graph
    /// can be walked when an input is re-calibrated.
    pub inputs: Vec<String>,
}

impl<T: Scalar> DerivedParameter<T> {
    /// A derived value is production-grade only if its own result is validated.
    /// Input validation is checked by the profile compiler, which has the parameter
    /// table; this crate has no lookup table and must not pretend to.
    #[must_use]
    pub fn is_production_grade(&self) -> bool {
        self.result.is_production_grade()
    }
}

/// A non-physical configuration quantity: a count, a slot index, an enum selection.
///
/// It has a range or an enumerated domain, but no unit and no uncertainty — asking
/// for the 1-sigma uncertainty of "number of feeder slots" is a category error.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StructuralParameter {
    /// What this counts or selects, e.g. `"feeder.slot_count"`.
    pub name: String,
    /// The value.
    pub value: i64,
    /// Inclusive lower bound.
    pub min: i64,
    /// Inclusive upper bound.
    pub max: i64,
}

impl StructuralParameter {
    /// Construct, checking the range.
    ///
    /// # Errors
    /// [`ParameterError::InvertedEnvelope`] or [`ParameterError::ValueOutOfEnvelope`].
    pub fn new(name: &str, value: i64, min: i64, max: i64) -> Result<Self, ParameterError> {
        if min > max {
            return Err(ParameterError::InvertedEnvelope);
        }
        if value < min || value > max {
            return Err(ParameterError::ValueOutOfEnvelope);
        }
        Ok(StructuralParameter { name: name.to_owned(), value, min, max })
    }
}

/// A name or hash. No envelope, by Axiom A6.
///
/// Wrapping this in a newtype rather than using a bare `String` is what stops a
/// firmware build hash from being passed where a serial number is expected.
#[derive(Debug, Clone, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Identifier(pub String);

impl Identifier {
    /// Borrow the underlying text.
    #[must_use]
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl fmt::Display for Identifier {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.0)
    }
}

/// Axis identifier. This machine has 4 motion axes. Distinct from a
/// [`StructuralParameter`] count because the actual set of axes is fixed at compile
/// time for this machine class, not something the profile compiler infers from an
/// arbitrary axis count.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, PartialOrd, Ord, Serialize, Deserialize)]
pub enum AxisId {
    /// Horizontal gantry travel. Legacy soft limit: -660.00 mm.
    X,
    /// Cross gantry travel. Legacy soft limit: -430.00 mm.
    Y,
    /// Nozzle vertical drive.
    Z,
    /// Nozzle rotation (theta), 0..360 degrees.
    ///
    /// **Open question, unresolved.** The legacy report describes the drives as
    /// "Closed-Loop Servo / Stepper" without distinguishing them per axis. If R turns
    /// out to be an open-loop stepper, no position feedback exists for it and
    /// following-error detection on this axis is *impossible*, not merely unimplemented.
    /// [`crate::runtime_contract::AxisFeedback`] carries that distinction so the
    /// difference is visible in the proof object rather than assumed.
    R,
}

impl AxisId {
    /// All axes on this machine, in a stable order.
    pub const ALL: [AxisId; 4] = [AxisId::X, AxisId::Y, AxisId::Z, AxisId::R];

    /// Single-letter designation as used in the legacy protocol's axis sub-ID byte.
    #[must_use]
    pub const fn letter(self) -> &'static str {
        match self {
            AxisId::X => "X",
            AxisId::Y => "Y",
            AxisId::Z => "Z",
            AxisId::R => "R",
        }
    }

    /// The natural unit of this axis's position: millimetres for the linear axes,
    /// degrees for rotation.
    #[must_use]
    pub const fn position_unit(self) -> Unit {
        match self {
            AxisId::X | AxisId::Y | AxisId::Z => Unit::Millimeter,
            AxisId::R => Unit::Degree,
        }
    }
}

impl fmt::Display for AxisId {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(self.letter())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn legacy(field: &str) -> ParameterSource {
        ParameterSource::MigratedLegacyCalibration { legacy_field: field.to_owned() }
    }

    #[test]
    fn value_outside_envelope_is_rejected() {
        let e = PhysicalParameter::new(
            10.0,
            Unit::Millimeter,
            0.0,
            5.0,
            0.01,
            legacy("fdsj.txt:slot1.x"),
            ValidationState::Unvalidated,
        );
        assert_eq!(e, Err(ParameterError::ValueOutOfEnvelope));
    }

    #[test]
    fn inverted_envelope_is_rejected_before_value_check() {
        let e = PhysicalParameter::new(
            1.0,
            Unit::Millimeter,
            5.0,
            0.0,
            0.0,
            ParameterSource::Nameplate,
            ValidationState::Unvalidated,
        );
        assert_eq!(e, Err(ParameterError::InvertedEnvelope));
    }

    #[test]
    fn nan_is_not_physical_truth() {
        let e = PhysicalParameter::new(
            f64::NAN,
            Unit::Millimeter,
            -1.0,
            1.0,
            0.0,
            ParameterSource::MeasuredCalibration,
            ValidationState::Unvalidated,
        );
        assert_eq!(e, Err(ParameterError::NonFiniteScalar));
    }

    #[test]
    fn negative_uncertainty_is_rejected() {
        let e = PhysicalParameter::new(
            0.0,
            Unit::Millimeter,
            -1.0,
            1.0,
            -0.1,
            ParameterSource::MeasuredCalibration,
            ValidationState::Unvalidated,
        );
        assert_eq!(e, Err(ParameterError::InvalidUncertainty));
    }

    #[test]
    fn an_estimate_cannot_claim_to_be_validated() {
        let e = PhysicalParameter::new(
            0.0,
            Unit::Millimeter,
            -1.0,
            1.0,
            0.5,
            ParameterSource::EngineeringEstimate { rationale: "guessed".into() },
            ValidationState::Validated { by: "op".into(), at_unix_millis: 0 },
        );
        assert_eq!(e, Err(ParameterError::EstimateCannotBeValidated));
    }

    #[test]
    fn migrated_value_is_never_production_grade_until_validated() {
        let p = PhysicalParameter::migrated_mm(-534.04, -660.0, 0.0, 0.005, "fdsj.txt:slot1.x")
            .expect("valid envelope");
        assert!(!p.is_production_grade());
        assert!(p.envelope_contains(-660.0));
        assert!(!p.envelope_contains(-660.01));
    }

    #[test]
    fn structural_parameter_has_no_unit_and_checks_range() {
        assert!(StructuralParameter::new("feeder.slot_count", 12, 1, 12).is_ok());
        assert_eq!(
            StructuralParameter::new("feeder.slot_count", 13, 1, 12),
            Err(ParameterError::ValueOutOfEnvelope)
        );
    }

    #[test]
    fn r_axis_reports_degrees_not_millimetres() {
        assert_eq!(AxisId::R.position_unit(), Unit::Degree);
        assert_eq!(AxisId::X.position_unit(), Unit::Millimeter);
    }
}
