//! mm ↔ command pulses, and the Delta electronic gear that decides the ratio.
//!
//! # ⚠⚠ The number this machine does not know
//!
//! `CLAUDE.md` is explicit: the legacy `QsDsumaT9L = 100 pulses/mm` was true of the *old*
//! drives' electronic gear, and that gear is gone. On the Delta it is `P1-44`/`P1-45`, read
//! on 2026-10-05 as the **factory default `128`/`10`** — 100,000 command pulses per motor
//! revolution. At a 10 mm ball-screw lead and a 1:1 belt that is 10,000 pulses/mm, two
//! orders of magnitude from the migrated figure. One of the belt ratio, the gear, or the
//! migrated number is not what this project thinks it is, **and only a ruler settles
//! which**.
//!
//! So this module does not pick. It carries the scale together with [`ScaleSource`], and
//! [`PulseScale::is_authoritative`] is `false` for anything that has not been measured on
//! this machine. `crate::zmc::gantry` refuses live motion on a non-authoritative scale and
//! runs the dry run on it happily — a dry run against an unverified scale is exactly how
//! you find out what the scale would have to be.
//!
//! # ⚠⚠ Y1 and Y2 must carry byte-identical gears
//!
//! `docs/HARDWARE-FINDINGS.md` §3 records that **nothing on this machine detects racking**.
//! A gear mismatch between the two `Y` drives twists the gantry and no instrument sees it.
//! [`DeltaGear::identical_to`] is the check, and `Gantry::configure` makes it a
//! precondition rather than a recommendation.

use core::fmt;

/// Internal encoder counts per motor revolution on an `ASD-A2` with a 17-bit incremental
/// encoder, as the `A2` parameter table gives it (`P2-29`, read back as `1280000`).
pub const A2_COUNTS_PER_REV: u32 = 1_280_000;

/// The Delta electronic gear: `P1-44` (numerator `N`) over `P1-45` (denominator `M`).
///
/// The drive multiplies command pulses by `N/M` to get internal counts, so the command
/// pulses needed for one motor revolution are `counts_per_rev × M / N`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DeltaGear {
    /// `P1-44`, the numerator. Factory default `128`.
    pub p1_44: u32,
    /// `P1-45`, the denominator. Factory default `10`.
    pub p1_45: u32,
}

impl DeltaGear {
    /// The factory default as read from the gantry drive on 2026-10-05: `128` / `10`.
    ///
    /// ⚠ Recorded as read, and **not** as a value this machine should keep: at this gear
    /// one revolution is 100,000 command pulses, which is why a few thousand pulses looked
    /// like no motion at all.
    pub const FACTORY_DEFAULT: Self = Self { p1_44: 128, p1_45: 10 };

    /// Construct a gear, refusing a zero on either side.
    #[must_use]
    pub const fn new(p1_44: u32, p1_45: u32) -> Option<Self> {
        if p1_44 == 0 || p1_45 == 0 {
            None
        } else {
            Some(Self { p1_44, p1_45 })
        }
    }

    /// Command pulses for one motor revolution, at this gear.
    #[must_use]
    pub fn command_pulses_per_rev(self) -> f64 {
        f64::from(A2_COUNTS_PER_REV) * f64::from(self.p1_45) / f64::from(self.p1_44)
    }

    /// Whether two drives carry the same gear.
    ///
    /// ⚠⚠ For `Y1` against `Y2` this is not a nicety. Nothing on this machine detects
    /// racking, so a mismatch here is a mechanical fault that runs silently.
    #[must_use]
    pub fn identical_to(self, other: Self) -> bool {
        self == other
    }
}

impl fmt::Display for DeltaGear {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "P1-44/P1-45 = {}/{}", self.p1_44, self.p1_45)
    }
}

/// Where a pulses-per-mm figure came from, which decides whether it may move a machine.
#[derive(Debug, Clone, PartialEq)]
pub enum ScaleSource {
    /// The legacy configuration file's `100 pulses/mm`, migrated as data.
    ///
    /// ⚠ True of drives that are no longer fitted. Every coordinate expressed in it —
    /// feeder positions, nozzle offsets, the initial stop position — is in a unit this
    /// project cannot vouch for.
    MigratedLegacyUnverified,
    /// Computed from the drive gear and the mechanics as documented.
    ///
    /// ⚠ Arithmetic, not measurement: it inherits whatever the belt ratio and screw lead
    /// in `docs/HARDWARE-FINDINGS.md` §3 get wrong.
    ComputedFromMechanics {
        /// The drive's electronic gear.
        gear: DeltaGear,
        /// Millimetres of table travel per motor revolution, including any belt
        /// reduction. ⚠ `docs/HARDWARE-FINDINGS.md` §3 has the chain as motor →
        /// timing-belt reduction → ball screw and does not pin the ratio.
        mm_per_motor_rev: f64,
    },
    /// Measured on this machine with a rule: commanded pulses against observed travel.
    ///
    /// ✓ The only source that may move a gantry.
    MeasuredWithRule {
        /// Pulses commanded during the measurement.
        pulses_commanded: f64,
        /// Travel observed, in millimetres.
        mm_observed: f64,
        /// `YYYY-MM-DD` of the measurement, for the evidence record.
        measured_on: &'static str,
    },
}

impl ScaleSource {
    /// Whether a scale from this source may command a live axis.
    #[must_use]
    pub const fn is_authoritative(&self) -> bool {
        matches!(self, ScaleSource::MeasuredWithRule { .. })
    }

    /// A one-line reason for a report, when it is not authoritative.
    #[must_use]
    pub const fn why_not_authoritative(&self) -> Option<&'static str> {
        match self {
            ScaleSource::MigratedLegacyUnverified => Some(
                "100 pulses/mm is the old drives' gear, and those drives are not fitted; \
                 it has never been checked against a rule on this machine",
            ),
            ScaleSource::ComputedFromMechanics { .. } => Some(
                "computed from a belt ratio and screw lead that docs/HARDWARE-FINDINGS.md \
                 §3 does not pin down; arithmetic, not measurement",
            ),
            ScaleSource::MeasuredWithRule { .. } => None,
        }
    }
}

/// Command pulses per millimetre, with its provenance attached.
#[derive(Debug, Clone, PartialEq)]
pub struct PulseScale {
    pulses_per_mm: f64,
    source: ScaleSource,
}

impl PulseScale {
    /// The migrated legacy figure, `100 pulses/mm`, marked unverified.
    #[must_use]
    pub fn migrated_legacy() -> Self {
        Self { pulses_per_mm: 100.0, source: ScaleSource::MigratedLegacyUnverified }
    }

    /// A scale computed from the drive gear and the documented mechanics.
    ///
    /// Returns `None` for a non-positive `mm_per_motor_rev`, which would make the scale
    /// infinite or negative.
    #[must_use]
    pub fn from_mechanics(gear: DeltaGear, mm_per_motor_rev: f64) -> Option<Self> {
        if !(mm_per_motor_rev.is_finite() && mm_per_motor_rev > 0.0) {
            return None;
        }
        Some(Self {
            pulses_per_mm: gear.command_pulses_per_rev() / mm_per_motor_rev,
            source: ScaleSource::ComputedFromMechanics { gear, mm_per_motor_rev },
        })
    }

    /// A scale measured on this machine: pulses commanded against millimetres observed.
    ///
    /// Returns `None` unless both figures are finite and positive — a measurement of zero
    /// travel measures nothing.
    #[must_use]
    pub fn measured(
        pulses_commanded: f64,
        mm_observed: f64,
        measured_on: &'static str,
    ) -> Option<Self> {
        if !(pulses_commanded.is_finite() && pulses_commanded > 0.0) {
            return None;
        }
        if !(mm_observed.is_finite() && mm_observed > 0.0) {
            return None;
        }
        Some(Self {
            pulses_per_mm: pulses_commanded / mm_observed,
            source: ScaleSource::MeasuredWithRule { pulses_commanded, mm_observed, measured_on },
        })
    }

    /// Pulses per millimetre.
    #[must_use]
    pub const fn pulses_per_mm(&self) -> f64 {
        self.pulses_per_mm
    }

    /// Where the figure came from.
    #[must_use]
    pub const fn source(&self) -> &ScaleSource {
        &self.source
    }

    /// Whether this scale may command a live axis. See [`ScaleSource::is_authoritative`].
    #[must_use]
    pub const fn is_authoritative(&self) -> bool {
        self.source.is_authoritative()
    }

    /// Convert millimetres to command pulses (units, since `UNITS` is 1).
    #[must_use]
    pub fn mm_to_units(&self, mm: f64) -> f64 {
        (mm * self.pulses_per_mm).round()
    }

    /// Convert command pulses back to millimetres.
    #[must_use]
    pub fn units_to_mm(&self, units: f64) -> f64 {
        units / self.pulses_per_mm
    }

    /// The disagreement between this scale and another, as a ratio of the larger to the
    /// smaller.
    ///
    /// This is the number that makes the open question concrete: the migrated figure
    /// against the factory gear at a 10 mm lead differs by a factor of 100, and a report
    /// that prints the factor is harder to ignore than one that prints two numbers.
    #[must_use]
    pub fn disagreement_factor(&self, other: &Self) -> f64 {
        let (a, b) = (self.pulses_per_mm, other.pulses_per_mm);
        if a <= 0.0 || b <= 0.0 {
            return f64::INFINITY;
        }
        if a > b {
            a / b
        } else {
            b / a
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_factory_gear_is_one_hundred_thousand_pulses_per_revolution() {
        // 1,280,000 counts/rev ÷ (128/10) = 100,000 command pulses/rev. This is the figure
        // that explains "the drive counts pulses but does not turn".
        assert!((DeltaGear::FACTORY_DEFAULT.command_pulses_per_rev() - 100_000.0).abs() < 1e-6);
    }

    #[test]
    fn a_zero_on_either_side_of_the_gear_is_refused() {
        assert!(DeltaGear::new(0, 10).is_none());
        assert!(DeltaGear::new(128, 0).is_none());
        assert!(DeltaGear::new(128, 10).is_some());
    }

    #[test]
    fn only_a_measured_scale_is_authoritative() {
        assert!(!PulseScale::migrated_legacy().is_authoritative());
        let computed =
            PulseScale::from_mechanics(DeltaGear::FACTORY_DEFAULT, 10.0).expect("positive lead");
        assert!(!computed.is_authoritative());
        let measured = PulseScale::measured(100_000.0, 10.0, "2026-10-05").expect("positive");
        assert!(measured.is_authoritative());
    }

    #[test]
    fn a_non_authoritative_scale_always_says_why() {
        for s in [
            PulseScale::migrated_legacy(),
            PulseScale::from_mechanics(DeltaGear::FACTORY_DEFAULT, 10.0).expect("lead"),
        ] {
            assert!(s.source().why_not_authoritative().is_some());
        }
    }

    #[test]
    fn the_migrated_figure_and_the_factory_gear_disagree_by_a_factor_of_one_hundred() {
        // The open question in CLAUDE.md, as arithmetic: 10,000 pulses/mm from the gear at
        // a 10 mm lead, against 100 pulses/mm migrated.
        let computed = PulseScale::from_mechanics(DeltaGear::FACTORY_DEFAULT, 10.0).expect("lead");
        assert!((computed.pulses_per_mm() - 10_000.0).abs() < 1e-6);
        let factor = computed.disagreement_factor(&PulseScale::migrated_legacy());
        assert!((factor - 100.0).abs() < 1e-9, "factor was {factor}");
    }

    #[test]
    fn a_measurement_of_no_travel_measures_nothing() {
        assert!(PulseScale::measured(1000.0, 0.0, "2026-10-05").is_none());
        assert!(PulseScale::measured(0.0, 10.0, "2026-10-05").is_none());
    }

    #[test]
    fn mm_round_trips_through_units() {
        let s = PulseScale::measured(10_000.0, 1.0, "2026-10-05").expect("positive");
        assert!((s.units_to_mm(s.mm_to_units(12.345)) - 12.345).abs() < 1e-6);
    }

    #[test]
    fn identical_gears_are_required_of_the_two_y_drives() {
        let a = DeltaGear::new(128, 10).expect("gear");
        let b = DeltaGear::new(128, 10).expect("gear");
        let c = DeltaGear::new(128, 1).expect("gear");
        assert!(a.identical_to(b));
        assert!(!a.identical_to(c));
    }
}
