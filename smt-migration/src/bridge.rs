//! Bridge from parsed legacy rows to typed `smt-contract` values.
//!
//! This is where `CLAUDE.md` item 4 is fulfilled: legacy calibration becomes
//! `PhysicalParameter<T>` tagged `ParameterSource::MigratedLegacyCalibration` and
//! `ValidationState::Unvalidated`. Nothing here is production-grade, by construction —
//! `smt_contract::profile::freeze` will refuse a profile until each value is
//! re-validated against the machine.
//!
//! Uncertainty is the file's own resolution (two decimal places on positions →
//! ±0.005 mm), never zero. Zero uncertainty would be a fabricated precision claim
//! (Axiom A6).

use crate::feeder::FeederSlot;
use crate::nozzle::HeadStation;
use crate::panel::PanelPosition;
use smt_contract::physical_parameter::{ParameterError, PhysicalParameter, StructuralParameter};

/// An (X, Y) offset pair as migrated parameters.
pub type OffsetPair = (PhysicalParameter<f64>, PhysicalParameter<f64>);

/// Quantisation of a two-decimal position in the legacy files: ±0.005 mm.
pub const POSITION_RESOLUTION_MM: f64 = 0.005;

/// The generous X/Y envelope migrated values are validated against. The negative limits
/// are documented (-660 / -430); the positive bound is provisional (see the migration
/// plan) and intentionally loose so a real coordinate is never rejected at parse time —
/// tightening it is the profile compiler's job once the true limit is measured.
const ENVELOPE_MIN_MM: f64 = -700.0;
const ENVELOPE_MAX_MM: f64 = 100.0;

fn mm(value: f64, legacy_field: &str) -> Result<PhysicalParameter<f64>, ParameterError> {
    PhysicalParameter::migrated_mm(
        value,
        ENVELOPE_MIN_MM,
        ENVELOPE_MAX_MM,
        POSITION_RESOLUTION_MM,
        legacy_field,
    )
}

/// One feeder slot's pick position as typed, migrated parameters.
///
/// Only X and Y are migrated, and they stay in the legacy negative frame (100 pulses/mm)
/// they were read in: never to be used unconverted. The slot's 取料高度 pick height is in
/// the old Z frame and its 角度补偿 compensation has an unmeasured sign, so neither is
/// turned into a typed parameter here (see [`crate::feeder`]).
#[derive(Debug, Clone, PartialEq)]
pub struct MigratedFeeder {
    /// Slot index as a structural (non-physical) parameter.
    pub slot: StructuralParameter,
    /// Pick X, legacy frame.
    pub x: PhysicalParameter<f64>,
    /// Pick Y, legacy frame.
    pub y: PhysicalParameter<f64>,
}

/// Convert a parsed feeder slot to migrated parameters.
///
/// # Errors
/// [`ParameterError`] if a coordinate falls outside the (deliberately loose) migration
/// envelope, which would indicate a corrupt file rather than a real position.
pub fn migrate_feeder(slot: &FeederSlot) -> Result<MigratedFeeder, ParameterError> {
    Ok(MigratedFeeder {
        slot: StructuralParameter::new(
            "feeder.slot",
            slot.index,
            1,
            i64::from(crate::machine_config::FEEDERS),
        )?,
        x: mm(slot.x_mm, "fdsj.txt:slot.x")?,
        y: mm(slot.y_mm, "fdsj.txt:slot.y")?,
    })
}

/// One fitted head's nozzle offsets as typed, migrated parameters. Empty heads (`无`)
/// produce `None` — an empty station has no meaningful offsets to migrate.
///
/// # Errors
/// [`ParameterError`] if an offset is non-finite.
pub fn migrate_head(head: &HeadStation) -> Result<Option<OffsetPair>, ParameterError> {
    if head.nozzle.is_none() {
        return Ok(None);
    }
    // Offsets are small; a tight envelope catches a corrupt value that the coordinate
    // envelope would wave through.
    let off = |v: f64, field: &str| {
        PhysicalParameter::migrated_mm(v, -10.0, 10.0, POSITION_RESOLUTION_MM, field)
    };
    Ok(Some((
        off(head.offset_x_mm, "xzsj.txt:head.offset_x")?,
        off(head.offset_y_mm, "xzsj.txt:head.offset_y")?,
    )))
}

/// A panel board position as typed, migrated parameters.
///
/// # Errors
/// [`ParameterError`] if a coordinate is out of the migration envelope.
pub fn migrate_panel_position(pos: &PanelPosition) -> Result<OffsetPair, ParameterError> {
    Ok((mm(pos.x_mm, "pbsj.txt:position.x")?, mm(pos.y_mm, "pbsj.txt:position.y")?))
}

#[cfg(test)]
mod tests {
    use super::*;
    use smt_contract::physical_parameter::ParameterSource;

    fn slot() -> FeederSlot {
        FeederSlot {
            index: 1,
            name: None,
            package: None,
            x_mm: -534.04,
            y_mm: -405.19,
            angle_comp_deg: Some(0.0),
            pick_height_legacy_mm: Some(-15.0),
            interval_ms: Some(50.0),
            feeder_pitch_mm: Some(12),
        }
    }

    #[test]
    fn a_migrated_feeder_is_tagged_and_unvalidated() {
        let m = migrate_feeder(&slot()).expect("migrates");
        assert_eq!(m.x.value(), -534.04);
        assert!(!m.x.is_production_grade(), "migrated is never production-grade yet");
        assert!(matches!(
            m.x.source(),
            ParameterSource::MigratedLegacyCalibration { legacy_field } if legacy_field == "fdsj.txt:slot.x"
        ));
        assert_eq!(m.x.uncertainty(), POSITION_RESOLUTION_MM);
    }

    #[test]
    fn an_empty_head_migrates_to_no_offsets() {
        let empty = HeadStation {
            head: 5,
            nozzle: None,
            z_baseline_mm: -25.0,
            offset_x_mm: 0.1,
            offset_y_mm: -1.1,
        };
        assert_eq!(migrate_head(&empty).expect("ok"), None);
    }

    #[test]
    fn a_fitted_head_migrates_its_offsets() {
        let fitted = HeadStation {
            head: 1,
            nozzle: Some(501),
            z_baseline_mm: -24.4,
            offset_x_mm: 0.1,
            offset_y_mm: 0.05,
        };
        let (x, y) = migrate_head(&fitted).expect("ok").expect("fitted");
        assert_eq!(x.value(), 0.1);
        assert_eq!(y.value(), 0.05);
    }

    #[test]
    fn a_panel_position_migrates_without_a_z() {
        let pos = PanelPosition { index: 1, x_mm: -62.37, y_mm: -212.68 };
        let (x, y) = migrate_panel_position(&pos).expect("migrates");
        assert_eq!(x.value(), -62.37);
        assert_eq!(y.value(), -212.68);
    }
}
