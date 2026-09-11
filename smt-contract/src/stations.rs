//! Named machine positions, and what happens to a part that must not be placed.
//!
//! Three positions this machine has and the rewrite did not model
//! (`docs/VENDOR-APP-FEATURES.md` §3.9): the **reject position** (抛料位置, where a part
//! goes when it must not go on the board), the **park position** (关机坐标, where the
//! gantry sits when the machine shuts down), and the **nozzle-change station**.
//!
//! # Why this is a correctness hole and not a convenience
//!
//! [`crate::evidence::CorrectionRejection`] already exists: vision can look at a part on
//! the nozzle and decide the correction is out of bounds, or that it never got a usable
//! frame. What the code had no way to express is **what then happens to the part**. There
//! were exactly two things the software could do, and both are wrong:
//!
//! * place it anyway — put a part the machine could not identify onto a customer's board;
//! * blow it off wherever the nozzle happens to be — which on a placer is over the board.
//!
//! So this module makes the disposition explicit, and makes it **refusable**. A machine
//! whose reject position has not been taught cannot discard a part, and
//! [`StationBook::admits_production`] says so before a job starts rather than after a
//! part is already stuck to a nozzle over a board.
//!
//! # Nothing here is invented
//!
//! The legacy machine has these coordinates; `docs/legacy-system-report.md` does not
//! record them, and no capture of them exists yet. So every station starts
//! [`StationState::NotTaught`] and [`StationBook::gaps`] says which — per Axiom A6, a
//! missing coordinate is a gap, never a plausible default. "Somewhere off the left of the
//! board" is exactly the kind of plausible default that drops a 0402 into a rail.
//!
//! # ⚠ Safety
//!
//! Every move this module describes is a gantry move over a machine with no guard
//! interlock, whose only automatic stop is a person's hand on the E-stop — single
//! channel, no external device monitoring (`docs/SAFETY-RESIDUALS.md`). Parking on
//! shutdown is a *commanded* park: if the host dies, the gantry stops wherever the
//! firmware last left it, and this module cannot change that. Nothing here is a stop
//! guarantee.

use crate::physical_parameter::{
    ParameterError, ParameterSource, PhysicalParameter, Unit, ValidationState,
};

/// A named position on the machine, distinct from any job coordinate.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash)]
pub enum MachineStation {
    /// 抛料位置 — where a part that must not be placed is blown off.
    ///
    /// ⚠ Over a bin, not over the board and not over the rails. Nothing in software can
    /// check that; teaching it is the operator's act and this type only records that it
    /// happened.
    Reject,
    /// 关机坐标 — where the gantry parks, clear of the board, on shutdown.
    Park,
    /// Where a head goes to have its nozzle changed.
    NozzleChange,
}

impl MachineStation {
    /// Every station.
    pub const ALL: [MachineStation; 3] =
        [MachineStation::Reject, MachineStation::Park, MachineStation::NozzleChange];

    /// The vendor UI's name for this position, so an operator recognises it.
    #[must_use]
    pub const fn legacy_label(self) -> &'static str {
        match self {
            MachineStation::Reject => "抛料位置",
            MachineStation::Park => "关机坐标",
            MachineStation::NozzleChange => "换嘴位置",
        }
    }

    /// Whether production may start without this station taught.
    ///
    /// Only the reject position blocks: a job that cannot discard a part has no legal
    /// action left when vision refuses one. A park position that is untaught costs a
    /// tidy shutdown; an untaught nozzle-change station costs a manual nozzle swap.
    #[must_use]
    pub const fn blocks_production(self) -> bool {
        matches!(self, MachineStation::Reject)
    }
}

/// A taught position: X and Y always, Z only where the station needs a depth.
#[derive(Debug, Clone, PartialEq)]
pub struct StationPoint {
    /// Machine X, millimetres.
    pub x: PhysicalParameter<f64>,
    /// Machine Y, millimetres.
    pub y: PhysicalParameter<f64>,
    /// Machine Z, millimetres, where the station has a taught depth.
    ///
    /// `None` means the station was taught in X/Y only — the nozzle stays at the safe
    /// height. It does **not** mean Z zero; a Z of zero on this machine is the top of
    /// travel or the board surface depending on convention, and neither is a safe thing
    /// to infer from an absent value.
    pub z: Option<PhysicalParameter<f64>>,
}

/// A taught position and when it was taught.
#[derive(Debug, Clone, PartialEq)]
pub struct Teaching {
    /// Where it is.
    pub point: StationPoint,
    /// When it was taught, Unix milliseconds UTC — the archive clock, not the monotonic
    /// one. A station taught before the last mechanical work on the machine is a stale
    /// coordinate, and the timestamp is how anyone ever finds that out.
    pub at_unix_millis: i64,
}

/// Whether a station has been taught.
///
/// The taught arm is boxed so the two variants are the same size: `NotTaught` is the
/// common case on this machine and carrying three `PhysicalParameter`s' worth of unused
/// space for it is waste clippy is right to object to.
#[derive(Debug, Clone, PartialEq)]
pub enum StationState {
    /// No coordinate exists for this station. The only honest state for the machine as
    /// built, since the legacy report does not record these positions.
    NotTaught,
    /// Taught, with the point and when.
    Taught(Box<Teaching>),
}

impl StationState {
    /// The point, if this station has one.
    #[must_use]
    pub const fn point(&self) -> Option<&StationPoint> {
        match self {
            StationState::NotTaught => None,
            StationState::Taught(t) => Some(&t.point),
        }
    }

    /// Whether this station has been taught.
    #[must_use]
    pub const fn is_taught(&self) -> bool {
        matches!(self, StationState::Taught(_))
    }
}

/// Why a part must not go onto the board.
///
/// Each variant is a thing some other part of the system already decides; this enum is
/// what carries that decision into a physical action instead of letting it evaporate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DiscardReason {
    /// Vision produced a correction outside the allowed bound
    /// ([`crate::evidence::CorrectionRejection`]).
    VisionCorrectionRejected,
    /// Vision produced no usable result at all — no frame, or no confident match.
    NoVisionResult,
    /// The part on the nozzle is not the part the program expects.
    WrongPart,
    /// Vacuum was lost or never achieved in flight, so what is on the nozzle — if
    /// anything — is unknown.
    ///
    /// ⚠ This one may well discard nothing, because the part may already have fallen.
    /// Going to the reject station anyway is deliberate: purging over a bin is the only
    /// place a part of unknown state may be blown off.
    VacuumFault,
    /// The operator stopped the job with a part on a nozzle.
    OperatorAbort,
}

impl DiscardReason {
    /// Whether the part may be put back into its feeder instead of discarded.
    ///
    /// Always `false`, deliberately, and the method exists to say so where someone would
    /// otherwise be tempted: a part that failed vision failed for a reason that is
    /// usually *the part*, and returning it to the tape means picking it again and
    /// failing again, or worse, placing it the time vision happens to pass it.
    #[must_use]
    pub const fn may_return_to_feeder(self) -> bool {
        false
    }
}

/// What is to be done with a part currently on a nozzle.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PartDisposition {
    /// Place it where the program says.
    Place,
    /// Carry it to the reject station and blow it off.
    Discard(DiscardReason),
}

/// Why a disposition could not be carried out.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum DispositionRefusal {
    /// The station this disposition needs has never been taught.
    ///
    /// ⚠ For [`MachineStation::Reject`] this is the serious one: the machine is holding a
    /// part it must not place and has nowhere legal to put it. The correct response is to
    /// stop with the part still on the nozzle and tell a person, **not** to place it and
    /// not to purge where the head happens to be.
    NotTaught(MachineStation),
}

/// The machine's taught positions.
#[derive(Debug, Clone, PartialEq)]
pub struct StationBook {
    reject: StationState,
    park: StationState,
    nozzle_change: StationState,
}

impl StationBook {
    /// The machine as built: nothing taught.
    ///
    /// The legacy machine has all three positions — it is running right now — but
    /// `docs/legacy-system-report.md` does not record them and no capture of them exists.
    /// Inventing them would be a fabricated calibration (A6), so they are absent and
    /// [`StationBook::gaps`] says which.
    #[must_use]
    pub const fn as_built() -> Self {
        Self {
            reject: StationState::NotTaught,
            park: StationState::NotTaught,
            nozzle_change: StationState::NotTaught,
        }
    }

    /// A station's state.
    #[must_use]
    pub const fn get(&self, station: MachineStation) -> &StationState {
        match station {
            MachineStation::Reject => &self.reject,
            MachineStation::Park => &self.park,
            MachineStation::NozzleChange => &self.nozzle_change,
        }
    }

    /// Record a taught position.
    pub fn teach(&mut self, station: MachineStation, point: StationPoint, at_unix_millis: i64) {
        let state = StationState::Taught(Box::new(Teaching { point, at_unix_millis }));
        match station {
            MachineStation::Reject => self.reject = state,
            MachineStation::Park => self.park = state,
            MachineStation::NozzleChange => self.nozzle_change = state,
        }
    }

    /// Every station that has not been taught, in a stable order.
    #[must_use]
    pub fn gaps(&self) -> Vec<MachineStation> {
        MachineStation::ALL.into_iter().filter(|s| !self.get(*s).is_taught()).collect()
    }

    /// Whether a production job may start.
    ///
    /// # Errors
    ///
    /// [`DispositionRefusal::NotTaught`] naming the first blocking station. Today that is
    /// only the reject position, because a job that cannot discard a part has no legal
    /// move when vision refuses one — and finding that out mid-board, with a part stuck
    /// to a nozzle over a customer's PCB, is the failure this check exists to prevent.
    pub fn admits_production(&self) -> Result<(), DispositionRefusal> {
        for station in MachineStation::ALL {
            if station.blocks_production() && !self.get(station).is_taught() {
                return Err(DispositionRefusal::NotTaught(station));
            }
        }
        Ok(())
    }

    /// Where a part under this disposition must be taken.
    ///
    /// Returns `None` for [`PartDisposition::Place`] — a placement's target is the job's,
    /// not this book's.
    ///
    /// # Errors
    ///
    /// [`DispositionRefusal::NotTaught`] when a discard is required and the reject
    /// station has no coordinate. The caller must stop holding the part, not improvise.
    pub fn resolve(
        &self,
        disposition: PartDisposition,
    ) -> Result<Option<&StationPoint>, DispositionRefusal> {
        match disposition {
            PartDisposition::Place => Ok(None),
            PartDisposition::Discard(_) => self
                .get(MachineStation::Reject)
                .point()
                .map(Some)
                .ok_or(DispositionRefusal::NotTaught(MachineStation::Reject)),
        }
    }

    /// Where the gantry parks on shutdown, if that has been taught.
    ///
    /// ⚠ An untaught park position is not a fault: the gantry simply stays where it
    /// stopped. It is a tidiness loss, not a safety one — and it would be a safety claim
    /// to say otherwise, because a *commanded* park does not happen if the host or the
    /// link is already dead, which is exactly when you would want it.
    #[must_use]
    pub const fn park_point(&self) -> Option<&StationPoint> {
        self.park.point()
    }
}

impl Default for StationBook {
    fn default() -> Self {
        Self::as_built()
    }
}

/// Build a station point from taught millimetre values.
///
/// The envelope is the caller's: these are machine coordinates and the machine's travel
/// limits are what bound them. `uncertainty` is the teaching repeatability, which on a
/// hand-jogged position is the jog step, not the encoder resolution.
///
/// # Errors
///
/// [`ParameterError`] if any component falls outside `[min_mm, max_mm]` or is not finite.
pub fn taught_point(
    x_mm: f64,
    y_mm: f64,
    z_mm: Option<f64>,
    min_mm: f64,
    max_mm: f64,
    uncertainty_mm: f64,
) -> Result<StationPoint, ParameterError> {
    // A taught station is a live measurement on this machine, not migrated legacy data —
    // hence `MeasuredCalibration`. It stays `Unvalidated` until somebody verifies the
    // gantry actually reaches it, which is a separate act from jogging there once.
    let axis = |v: f64| {
        PhysicalParameter::new(
            v,
            Unit::Millimeter,
            min_mm,
            max_mm,
            uncertainty_mm,
            ParameterSource::MeasuredCalibration,
            ValidationState::Unvalidated,
        )
    };
    Ok(StationPoint {
        x: axis(x_mm)?,
        y: axis(y_mm)?,
        z: match z_mm {
            Some(v) => Some(axis(v)?),
            None => None,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn point() -> StationPoint {
        taught_point(-120.0, -300.0, Some(-18.0), -660.0, 50.0, 0.05).expect("inside the envelope")
    }

    #[test]
    fn the_as_built_machine_has_taught_nothing_and_says_which() {
        let book = StationBook::as_built();
        assert_eq!(
            book.gaps(),
            vec![MachineStation::Reject, MachineStation::Park, MachineStation::NozzleChange]
        );
        for station in MachineStation::ALL {
            assert!(book.get(station).point().is_none(), "{station:?} must have no coordinate");
        }
    }

    #[test]
    fn a_machine_that_cannot_discard_a_part_may_not_run_a_job() {
        let book = StationBook::as_built();
        assert_eq!(
            book.admits_production(),
            Err(DispositionRefusal::NotTaught(MachineStation::Reject))
        );
    }

    #[test]
    fn teaching_the_reject_position_is_what_unblocks_production() {
        let mut book = StationBook::as_built();
        // Park and nozzle-change are conveniences: neither unblocks a job.
        book.teach(MachineStation::Park, point(), 1);
        book.teach(MachineStation::NozzleChange, point(), 1);
        assert_eq!(
            book.admits_production(),
            Err(DispositionRefusal::NotTaught(MachineStation::Reject))
        );
        book.teach(MachineStation::Reject, point(), 2);
        assert_eq!(book.admits_production(), Ok(()));
        assert!(book.gaps().is_empty());
    }

    #[test]
    fn a_part_that_must_not_be_placed_has_nowhere_to_go_until_reject_is_taught() {
        let book = StationBook::as_built();
        // ⚠ The whole point: the refusal, not a purge over the board.
        let refusal = book
            .resolve(PartDisposition::Discard(DiscardReason::VisionCorrectionRejected))
            .unwrap_err();
        assert_eq!(refusal, DispositionRefusal::NotTaught(MachineStation::Reject));
    }

    #[test]
    fn every_discard_reason_resolves_to_the_reject_station_once_taught() {
        let mut book = StationBook::as_built();
        book.teach(MachineStation::Reject, point(), 9);
        for reason in [
            DiscardReason::VisionCorrectionRejected,
            DiscardReason::NoVisionResult,
            DiscardReason::WrongPart,
            DiscardReason::VacuumFault,
            DiscardReason::OperatorAbort,
        ] {
            let resolved = book.resolve(PartDisposition::Discard(reason)).expect("taught");
            assert_eq!(resolved, Some(&point()), "{reason:?} must go to the bin");
            // No reason ever puts a part back into the tape.
            assert!(!reason.may_return_to_feeder(), "{reason:?}");
        }
    }

    #[test]
    fn a_placement_takes_its_target_from_the_job_not_from_this_book() {
        let book = StationBook::as_built();
        assert_eq!(book.resolve(PartDisposition::Place), Ok(None), "untaught stations are fine");
    }

    #[test]
    fn an_untaught_park_is_absent_rather_than_a_default_coordinate() {
        let mut book = StationBook::as_built();
        assert!(book.park_point().is_none(), "there is no such thing as a default park");
        book.teach(MachineStation::Park, point(), 5);
        assert!(book.park_point().is_some());
    }

    #[test]
    fn a_station_taught_in_xy_only_has_no_z_rather_than_a_z_of_zero() {
        let p = taught_point(-10.0, -20.0, None, -660.0, 50.0, 0.05).expect("valid");
        assert!(p.z.is_none(), "absent Z must not become zero — zero is a real height here");
    }

    #[test]
    fn a_point_outside_the_travel_envelope_is_refused() {
        // Beyond the documented X limit: teaching this would drive the gantry into a stop.
        assert!(taught_point(-900.0, -300.0, None, -660.0, 50.0, 0.05).is_err());
    }

    #[test]
    fn only_the_reject_station_blocks_production() {
        assert!(MachineStation::Reject.blocks_production());
        assert!(!MachineStation::Park.blocks_production());
        assert!(!MachineStation::NozzleChange.blocks_production());
        assert_eq!(MachineStation::Reject.legacy_label(), "抛料位置");
    }
}
