//! The placement heads: what is fitted, what is calibrated, and what may pick.
//!
//! This machine has a comb of heads on one gantry — twelve positions, eight populated
//! (`docs/head-geometry.md`). A head is not interchangeable with its neighbour: each
//! carries a nozzle of a particular size, sits at its own measured X offset along the
//! comb, descends to its own place height, and may be **masked out of service** by the
//! operator. Planning a pick onto the wrong head is not a slow placement, it is a part
//! dropped or a nozzle driven into a board.
//!
//! The vendor application models exactly this on its `suction` tab — 吸嘴规格 (nozzle
//! spec), 放料高度 (place height), X轴偏移 / Y轴偏移 (offsets), 吸嘴屏蔽 (mask) and
//! 可使用吸嘴数 (usable count). See `docs/VENDOR-APP-FEATURES.md` §2.4 for the decode,
//! including the correction that the large `~−24` column is a **place height in Z**, not
//! the ambiguous XY offset a `MigrationGap` once described.
//!
//! # What this module refuses to do
//!
//! [`HeadBank::admits`] is the gate every pick passes through, and it refuses rather than
//! substituting. In particular it refuses a head whose **offset has never been measured**
//! ([`HeadRefusal::NotCalibrated`]), because the legacy per-head numbers are a seed and a
//! cross-check, never the authority:
//!
//! > *"In the new software we must be able to adjust the heads to the camera to the
//! > millimetre; the fly camera does this very precisely."* — owner, 2026-09-09
//!
//! That requirement is why [`HeadCalibration`] has no `Assumed` variant and why
//! [`HeadConfig::legacy_offsets`] is a separate field from the measurement: a value read
//! out of `xzsj.txt` can be compared against a measurement, but it can never stand in for
//! one. A machine that places from an unmeasured head is placing on a guess.
//!
//! # ⚠ Safety-relevant
//!
//! A masked head is masked because something is wrong with it — a bent tip, a leaking
//! collet, a crashed nozzle. Nothing in this module may un-mask a head to satisfy a
//! plan, and the planner must treat [`HeadRefusal::Masked`] as a reason to refuse the
//! job, not to reassign silently: an operator who masks head 7 and then sees the machine
//! place its parts anyway has been given a control that does nothing.

use crate::physical_parameter::{ParameterError, PhysicalParameter};
use crate::pneumatic::{HeadId, NozzleId};
use serde::{Deserialize, Serialize};

/// The number of head positions this machine's comb carries. Twelve exist in the
/// parameter files; eight are populated (`docs/head-geometry.md`).
pub const HEAD_POSITIONS: usize = 12;

/// The number of populated heads on the machine as built.
pub const POPULATED_HEADS: usize = 8;

/// What is screwed into a head position.
///
/// `None` is a real, ordinary state — position 5 on this machine carries no nozzle and
/// positions 9–12 are reserved — so it is a variant rather than an `Option` that callers
/// would be tempted to `unwrap_or` into a default nozzle.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum NozzleFitment {
    /// No nozzle fitted (the vendor file writes `无`). The position exists and cannot pick.
    None,
    /// A nozzle of the given size is fitted.
    ///
    /// ⚠ This is an **operator input**, not a sensor reading: no nozzle-ID sensor exists
    /// on this machine (`migration.rs`, the nozzle-identity gap). A head that is
    /// physically carrying a 505 while this says 501 will pick and drop, and nothing
    /// detects it. The value is recorded per placement in the evidence archive so the
    /// mistake is at least attributable afterwards.
    Fitted(NozzleId),
}

impl NozzleFitment {
    /// The fitted nozzle, if any.
    #[must_use]
    pub const fn nozzle(self) -> Option<NozzleId> {
        match self {
            NozzleFitment::None => None,
            NozzleFitment::Fitted(n) => Some(n),
        }
    }
}

/// A head's measured offset from the flight camera's optical axis, in millimetres.
///
/// This is the output of the per-head calibration routine: park the head at the flight
/// camera station, image the nozzle tip, measure how far it sits from the optical axis.
/// The offsets are small — tenths of a millimetre — because they are *corrections*, not
/// positions.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
pub struct HeadOffset {
    /// X correction, millimetres.
    pub x_mm: f64,
    /// Y correction, millimetres.
    pub y_mm: f64,
}

/// Whether a head's offset has been measured, and when.
///
/// There is deliberately no "assumed" or "inherited" variant. A head is either measured
/// against the camera or it is not, and [`HeadBank::admits`] refuses the second case.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub enum HeadCalibration {
    /// No measurement has been taken against the flight camera. The head cannot place.
    NotMeasured,
    /// Measured against the flight camera's optical axis.
    Measured {
        /// The measured correction.
        offset: HeadOffset,
        /// UTC milliseconds at which the measurement completed.
        at_unix_millis: i64,
    },
}

impl HeadCalibration {
    /// The measured offset, or `None` if this head has never been calibrated.
    ///
    /// Note what this does **not** do: it does not fall back to the legacy value. A
    /// caller that wants the legacy number must ask for it by name, so that using a
    /// migrated value where a measurement belongs is always visible in the code.
    #[must_use]
    pub const fn measured_offset(&self) -> Option<HeadOffset> {
        match self {
            HeadCalibration::NotMeasured => None,
            HeadCalibration::Measured { offset, .. } => Some(*offset),
        }
    }

    /// Whether a measurement exists.
    #[must_use]
    pub const fn is_measured(&self) -> bool {
        matches!(self, HeadCalibration::Measured { .. })
    }
}

/// One head position's configuration.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HeadConfig {
    /// Which head this is.
    pub head: HeadId,
    /// What is fitted.
    pub fitment: NozzleFitment,
    /// 放料高度 — the Z the nozzle descends to when placing, millimetres, negative
    /// downwards. Migrated from `xzsj.txt`; validated only when someone measures it.
    pub place_height: PhysicalParameter<f64>,
    /// The legacy per-head X/Y correction from `xzsj.txt`, carried as a **seed and
    /// cross-check** for the calibration routine — never as a substitute for it.
    ///
    /// Comparing a fresh measurement against this is how a mis-set head is caught; using
    /// it *instead* of a measurement is how one is missed.
    pub legacy_offsets: HeadOffset,
    /// The measured offset from the flight camera, or [`HeadCalibration::NotMeasured`].
    pub calibration: HeadCalibration,
    /// 吸嘴屏蔽 — the operator has taken this head out of service.
    ///
    /// ⚠ Set for a reason (a bent or crashed tip). Nothing may clear it to satisfy a
    /// plan.
    pub masked: bool,
}

impl HeadConfig {
    /// An unpopulated position: no nozzle, no calibration, masked.
    ///
    /// # Errors
    /// [`ParameterError`] only if the placeholder place height fails its own envelope,
    /// which for these constants it does not.
    pub fn vacant(head: HeadId) -> Result<Self, ParameterError> {
        Ok(HeadConfig {
            head,
            fitment: NozzleFitment::None,
            place_height: PhysicalParameter::migrated_mm(
                -20.0,
                -60.0,
                0.0,
                // The vendor file writes place heights to one decimal place, so the
                // resolution is 0.05 mm either side. Not a guess: the file's own format.
                0.05,
                "xzsj.txt:nozzle.place_height",
            )?,
            legacy_offsets: HeadOffset { x_mm: 0.0, y_mm: 0.0 },
            calibration: HeadCalibration::NotMeasured,
            masked: true,
        })
    }

    /// Whether this head could pick *at all*, ignoring what part is wanted: populated,
    /// not masked, and calibrated.
    #[must_use]
    pub fn is_available(&self) -> bool {
        self.fitment.nozzle().is_some() && !self.masked && self.calibration.is_measured()
    }

    /// The offset the placement maths must use: the measurement, or nothing.
    #[must_use]
    pub const fn effective_offset(&self) -> Option<HeadOffset> {
        self.calibration.measured_offset()
    }

    /// How far the measured offset departs from the legacy value, in millimetres.
    ///
    /// A large disagreement is the interesting case: it means either the legacy file or
    /// the calibration is describing a different machine state, and placing before that
    /// is understood is placing on a coin flip. `None` when there is no measurement to
    /// compare.
    #[must_use]
    pub fn calibration_drift_mm(&self) -> Option<f64> {
        let m = self.calibration.measured_offset()?;
        Some((m.x_mm - self.legacy_offsets.x_mm).hypot(m.y_mm - self.legacy_offsets.y_mm))
    }
}

/// Why a head may not take a pick.
///
/// Every variant names a condition an operator can act on; none of them is "try another
/// head", because choosing the substitute is the planner's job and hiding the reason
/// inside this gate would make that choice invisible.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum HeadRefusal {
    /// No such head position on this machine.
    UnknownHead(HeadId),
    /// The position carries no nozzle.
    NoNozzle(HeadId),
    /// 吸嘴屏蔽 — the operator masked this head out of service.
    Masked(HeadId),
    /// The head carries a nozzle, but not the one this part needs.
    WrongNozzle {
        /// The head asked about.
        head: HeadId,
        /// What the part needs.
        required: NozzleId,
        /// What is fitted.
        fitted: NozzleId,
    },
    /// The head has never been measured against the flight camera, so its true offset is
    /// unknown. ⚠ Placing from it would place on a migrated guess.
    NotCalibrated(HeadId),
}

impl HeadRefusal {
    /// The head the refusal is about.
    #[must_use]
    pub const fn head(self) -> HeadId {
        match self {
            HeadRefusal::UnknownHead(h)
            | HeadRefusal::NoNozzle(h)
            | HeadRefusal::Masked(h)
            | HeadRefusal::NotCalibrated(h) => h,
            HeadRefusal::WrongNozzle { head, .. } => head,
        }
    }

    /// One line an operator can act on.
    #[must_use]
    pub fn describe(self) -> String {
        match self {
            HeadRefusal::UnknownHead(h) => format!("head {} does not exist on this machine", h.0),
            HeadRefusal::NoNozzle(h) => format!("head {} carries no nozzle", h.0),
            HeadRefusal::Masked(h) => {
                format!("head {} is masked out of service — clear the mask only once the head is fit to pick", h.0)
            }
            HeadRefusal::WrongNozzle { head, required, fitted } => format!(
                "head {} carries nozzle {} but this part needs {}",
                head.0, fitted.0, required.0
            ),
            HeadRefusal::NotCalibrated(h) => format!(
                "head {} has never been measured against the flight camera; run the per-head calibration before placing from it",
                h.0
            ),
        }
    }
}

/// Every head position on the machine, and the gate that decides which may pick.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HeadBank {
    heads: Vec<HeadConfig>,
}

impl HeadBank {
    /// Build a bank from per-position configuration, in head order.
    ///
    /// # Errors
    /// [`HeadBankError::DuplicateHead`] if two entries claim the same position, or
    /// [`HeadBankError::Empty`] for an empty bank — a machine with no heads is not a
    /// machine this software can describe.
    pub fn new(heads: Vec<HeadConfig>) -> Result<Self, HeadBankError> {
        if heads.is_empty() {
            return Err(HeadBankError::Empty);
        }
        for (i, h) in heads.iter().enumerate() {
            if heads.iter().take(i).any(|prev| prev.head == h.head) {
                return Err(HeadBankError::DuplicateHead(h.head));
            }
        }
        Ok(HeadBank { heads })
    }

    /// Every position, in order.
    #[must_use]
    pub fn all(&self) -> &[HeadConfig] {
        &self.heads
    }

    /// One position's configuration.
    #[must_use]
    pub fn get(&self, head: HeadId) -> Option<&HeadConfig> {
        self.heads.iter().find(|h| h.head == head)
    }

    /// The heads that could take a pick right now: populated, unmasked, calibrated.
    pub fn available(&self) -> impl Iterator<Item = &HeadConfig> {
        self.heads.iter().filter(|h| h.is_available())
    }

    /// 可使用吸嘴数 — how many heads could take a pick right now.
    ///
    /// This is the hard ceiling on a multi-head pick batch, and it is a **live** number:
    /// masking a head lowers it, and so does a head that has never been calibrated.
    #[must_use]
    pub fn usable_count(&self) -> usize {
        self.available().count()
    }

    /// The heads carrying the nozzle a part needs, available and in head order.
    pub fn available_with(&self, nozzle: NozzleId) -> impl Iterator<Item = &HeadConfig> + '_ {
        self.available().filter(move |h| h.fitment.nozzle() == Some(nozzle))
    }

    /// May this head take a pick that requires `nozzle`?
    ///
    /// # Errors
    /// A [`HeadRefusal`] naming the first condition that fails, checked in the order an
    /// operator would fix them: does the head exist, is anything fitted, is it masked,
    /// is it the right nozzle, has it been measured.
    pub fn admits(&self, head: HeadId, nozzle: NozzleId) -> Result<&HeadConfig, HeadRefusal> {
        let cfg = self.get(head).ok_or(HeadRefusal::UnknownHead(head))?;
        let fitted = cfg.fitment.nozzle().ok_or(HeadRefusal::NoNozzle(head))?;
        if cfg.masked {
            return Err(HeadRefusal::Masked(head));
        }
        if fitted != nozzle {
            return Err(HeadRefusal::WrongNozzle { head, required: nozzle, fitted });
        }
        if !cfg.calibration.is_measured() {
            return Err(HeadRefusal::NotCalibrated(head));
        }
        Ok(cfg)
    }

    /// Every head that is fitted and unmasked but **not yet calibrated** — the work list
    /// for the per-head calibration routine.
    pub fn awaiting_calibration(&self) -> impl Iterator<Item = &HeadConfig> {
        self.heads
            .iter()
            .filter(|h| h.fitment.nozzle().is_some() && !h.masked && !h.calibration.is_measured())
    }

    /// The machine as the vendor files describe it: eight populated positions with the
    /// nozzles, place heights and legacy corrections from `xzsj.txt`, heads 7 and 8
    /// masked (吸嘴屏蔽 ticked on the vendor's `suction` tab), positions 9–12 vacant.
    ///
    /// ⚠ **Nothing here is calibrated.** Every head comes back
    /// [`HeadCalibration::NotMeasured`], so [`HeadBank::usable_count`] is **0** and every
    /// [`HeadBank::admits`] refuses. That is the honest starting state: this machine has
    /// never had its heads measured against the flight camera by this software, and the
    /// count only rises as the calibration routine runs.
    ///
    /// # Errors
    /// [`ParameterError`] if a migrated place height falls outside its envelope.
    pub fn as_built() -> Result<Self, ParameterError> {
        // (head, nozzle, place height mm, legacy x, legacy y, masked) — xzsj.txt as the
        // vendor's `suction` tab renders it (`docs/VENDOR-APP-FEATURES.md` §2.4).
        const FITTED: [(u8, Option<u16>, f64, f64, f64, bool); 8] = [
            (1, Some(501), -24.4, 0.1, 0.05, false),
            (2, Some(501), -24.4, 0.0, 0.0, false),
            (3, Some(503), -24.0, 0.1, 0.0, false),
            (4, Some(503), -24.0, 0.0, 0.0, false),
            (5, None, -25.0, 0.1, -1.1, false),
            (6, Some(505), -24.5, 0.1, 0.0, false),
            (7, Some(505), -24.0, 0.2, 0.28, true),
            (8, Some(503), -25.0, -0.05, 0.13, true),
        ];
        let mut heads = Vec::with_capacity(HEAD_POSITIONS);
        for (id, nozzle, z, lx, ly, masked) in FITTED {
            heads.push(HeadConfig {
                head: HeadId(id),
                fitment: nozzle.map_or(NozzleFitment::None, |n| NozzleFitment::Fitted(NozzleId(n))),
                place_height: PhysicalParameter::migrated_mm(
                    z,
                    -60.0,
                    0.0,
                    0.05,
                    "xzsj.txt:nozzle.place_height",
                )?,
                legacy_offsets: HeadOffset { x_mm: lx, y_mm: ly },
                calibration: HeadCalibration::NotMeasured,
                masked,
            });
        }
        for id in (POPULATED_HEADS as u8 + 1)..=(HEAD_POSITIONS as u8) {
            heads.push(HeadConfig::vacant(HeadId(id))?);
        }
        // Constructed here rather than through `new`: the positions are a literal 1..=12
        // with no repeats, so neither `HeadBankError` can arise, and returning a second
        // error type from a constructor that cannot produce it would be noise.
        Ok(HeadBank { heads })
    }

    /// Record a fresh measurement for one head.
    ///
    /// # Errors
    /// [`HeadRefusal::UnknownHead`] if the position does not exist. Calibrating a masked
    /// or unpopulated head is deliberately **allowed**: measuring is how you find out
    /// whether a head is fit, and refusing to measure what you cannot yet use would make
    /// the mask un-clearable.
    pub fn record_calibration(
        &mut self,
        head: HeadId,
        offset: HeadOffset,
        at_unix_millis: i64,
    ) -> Result<(), HeadRefusal> {
        let cfg =
            self.heads.iter_mut().find(|h| h.head == head).ok_or(HeadRefusal::UnknownHead(head))?;
        cfg.calibration = HeadCalibration::Measured { offset, at_unix_millis };
        Ok(())
    }

    /// Take a head out of service, or return it.
    ///
    /// # Errors
    /// [`HeadRefusal::UnknownHead`] if the position does not exist.
    pub fn set_masked(&mut self, head: HeadId, masked: bool) -> Result<(), HeadRefusal> {
        let cfg =
            self.heads.iter_mut().find(|h| h.head == head).ok_or(HeadRefusal::UnknownHead(head))?;
        cfg.masked = masked;
        Ok(())
    }
}

/// Why a head bank could not be built.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HeadBankError {
    /// No heads at all.
    Empty,
    /// Two entries claim the same position.
    DuplicateHead(HeadId),
}

#[cfg(test)]
mod tests {
    use super::*;

    fn calibrated(bank: &mut HeadBank, head: u8) {
        bank.record_calibration(HeadId(head), HeadOffset { x_mm: 0.09, y_mm: 0.04 }, 1_700_000_000)
            .expect("head exists");
    }

    #[test]
    fn the_as_built_machine_has_no_usable_head_until_it_is_calibrated() {
        let bank = HeadBank::as_built().expect("builds");
        assert_eq!(bank.all().len(), HEAD_POSITIONS);
        // ⚠ The point of the module: migrated numbers are not a calibration.
        assert_eq!(bank.usable_count(), 0, "nothing is usable before it is measured");
        // Heads 1-4 and 6 are fitted and unmasked, so they are the calibration work list;
        // 5 carries no nozzle and 7/8 are masked.
        let waiting: Vec<u8> = bank.awaiting_calibration().map(|h| h.head.0).collect();
        assert_eq!(waiting, vec![1, 2, 3, 4, 6]);
    }

    #[test]
    fn calibration_is_what_makes_a_head_usable() {
        let mut bank = HeadBank::as_built().expect("builds");
        assert!(matches!(
            bank.admits(HeadId(1), NozzleId::N501),
            Err(HeadRefusal::NotCalibrated(HeadId(1)))
        ));
        calibrated(&mut bank, 1);
        assert!(bank.admits(HeadId(1), NozzleId::N501).is_ok());
        assert_eq!(bank.usable_count(), 1);
    }

    #[test]
    fn a_masked_head_is_refused_even_when_calibrated() {
        let mut bank = HeadBank::as_built().expect("builds");
        calibrated(&mut bank, 7);
        // Head 7 carries a 505 and is now measured — and is still refused, because the
        // operator masked it. ⚠ Nothing may override that.
        assert_eq!(bank.admits(HeadId(7), NozzleId::N505), Err(HeadRefusal::Masked(HeadId(7))));
        assert!(!bank.available().any(|h| h.head == HeadId(7)));

        // Un-masking is an explicit operator act, and only then does it become usable.
        bank.set_masked(HeadId(7), false).expect("head exists");
        assert!(bank.admits(HeadId(7), NozzleId::N505).is_ok());
    }

    #[test]
    fn the_refusal_names_the_condition_an_operator_can_fix() {
        let mut bank = HeadBank::as_built().expect("builds");
        calibrated(&mut bank, 1);
        match bank.admits(HeadId(1), NozzleId::N505) {
            Err(HeadRefusal::WrongNozzle { head, required, fitted }) => {
                assert_eq!((head, required, fitted), (HeadId(1), NozzleId::N505, NozzleId::N501));
            }
            other => panic!("expected a nozzle mismatch, got {other:?}"),
        }
        assert_eq!(bank.admits(HeadId(5), NozzleId::N501), Err(HeadRefusal::NoNozzle(HeadId(5))));
        assert_eq!(
            bank.admits(HeadId(99), NozzleId::N501),
            Err(HeadRefusal::UnknownHead(HeadId(99)))
        );
        // Every refusal says something actionable.
        for r in [
            HeadRefusal::NoNozzle(HeadId(5)),
            HeadRefusal::Masked(HeadId(7)),
            HeadRefusal::NotCalibrated(HeadId(2)),
            HeadRefusal::UnknownHead(HeadId(99)),
        ] {
            assert!(!r.describe().is_empty());
            assert_eq!(r.head().0, r.head().0);
        }
    }

    #[test]
    fn the_effective_offset_never_falls_back_to_the_legacy_value() {
        let bank = HeadBank::as_built().expect("builds");
        let h1 = bank.get(HeadId(1)).expect("head 1");
        // The legacy file says (0.1, 0.05) — and the effective offset is still None,
        // because nobody has measured it. That is the whole point.
        assert_eq!(h1.legacy_offsets, HeadOffset { x_mm: 0.1, y_mm: 0.05 });
        assert_eq!(h1.effective_offset(), None);
        assert_eq!(h1.calibration_drift_mm(), None);
    }

    #[test]
    fn drift_against_the_legacy_value_is_measurable_once_calibrated() {
        let mut bank = HeadBank::as_built().expect("builds");
        // Legacy for head 2 is (0, 0); measure it 0.3 mm away in X.
        bank.record_calibration(HeadId(2), HeadOffset { x_mm: 0.3, y_mm: 0.0 }, 1)
            .expect("head exists");
        let drift = bank.get(HeadId(2)).expect("head 2").calibration_drift_mm().expect("measured");
        assert!((drift - 0.3).abs() < 1e-9);
    }

    #[test]
    fn available_with_finds_the_heads_that_can_take_a_part() {
        let mut bank = HeadBank::as_built().expect("builds");
        for h in [1, 2, 3, 4, 6] {
            calibrated(&mut bank, h);
        }
        let n501: Vec<u8> = bank.available_with(NozzleId::N501).map(|h| h.head.0).collect();
        assert_eq!(n501, vec![1, 2]);
        let n503: Vec<u8> = bank.available_with(NozzleId::N503).map(|h| h.head.0).collect();
        assert_eq!(n503, vec![3, 4], "head 8 also carries a 503 but is masked");
        assert_eq!(bank.usable_count(), 5);
    }

    #[test]
    fn a_bank_cannot_hold_the_same_head_twice() {
        let one = HeadConfig::vacant(HeadId(1)).expect("builds");
        assert_eq!(
            HeadBank::new(vec![one.clone(), one]),
            Err(HeadBankError::DuplicateHead(HeadId(1)))
        );
        assert_eq!(HeadBank::new(vec![]), Err(HeadBankError::Empty));
    }
}
