//! Migration of the legacy machine's tuned calibration into typed parameters.
//!
//! The legacy machine works. Its parameter files hold years of tuning that nobody is
//! going to reproduce by hand, and the project brief is explicit: *this data must be
//! migrated, not thrown away.* This module is the typed landing zone for it.
//!
//! Every value here is tagged
//! [`ParameterSource::MigratedLegacyCalibration`]
//! with the legacy file and field it came from, and
//! [`ValidationState::Unvalidated`]
//! until someone re-verifies it against the machine under the new software. Migrated
//! is not the same as validated: these numbers were tuned against different firmware
//! with different timing, and [`crate::physical_parameter::PhysicalParameter::is_production_grade`]
//! returns `false` for all of them on purpose.
//!
//! # Ground truth has arrived — the real files corrected the report
//!
//! This module began as a *plan* built from the reverse-engineering report. The actual
//! exported parameter files are now parsed by the `smt-migration` crate, and they
//! corrected the report on several points that were wrong, not merely incomplete:
//!
//! - **`pbsj.txt` is a panel array, not a height-warping grid.** The report called it a
//!   "100-point surface matrix"; it is 100 board X/Y positions in a 10×10 layout, with
//!   no Z at all. The "100 missing Z values" this module once listed as a blocking gap
//!   never existed. Modelled now as [`PanelArray`].
//! - **There are 80 feeder positions, not 12.** The full table is in `fdsj.txt`.
//! - **`fzku.txt` column 2 is the nozzle number, not "Head Speed".** Confirmed by the
//!   real values (501/503/505/507).
//! - **Nozzle identity is configured per head** in `xzsj.txt` (`无` = empty station).
//! - **Feeder slot Z is an offset** — it is `0` in all 80 rows.
//!
//! Those gaps are resolved below. What remains in [`LegacyCalibrationSnapshot::gaps`] is
//! the genuinely-still-open set, and nothing here guesses a value it does not have: a
//! missing number is a [`MigrationGap`], never a plausible default. The executable
//! migration, with the real data and its own tests, is `smt-migration`.
//!
//! # Uncertainty is derived from the file's own resolution
//!
//! A position written as `-534.04` is quantised to 0.01 mm, so its uncertainty is at
//! best ±0.005 mm — and that is a statement about the *file*, not about the machine's
//! true positioning accuracy, which is unknown and larger. Recording zero uncertainty
//! would be the fabricated precision Axiom A6 exists to prevent.

use crate::physical_parameter::{
    AxisId, ParameterError, ParameterSource, PhysicalParameter, StructuralParameter, Unit,
    ValidationState,
};
use serde::{Deserialize, Serialize};

/// A legacy parameter file on the Windows host.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Serialize, Deserialize)]
pub enum LegacyFile {
    /// `fdsj.txt` — feeder slot coordinates.
    Feeder,
    /// `pbsj.txt` — panelize data: a 10x10 array of 100 board X/Y positions.
    Panel,
    /// `xjsj.txt` — camera optical centre, pixel scale, distortion coefficients.
    Camera,
    /// `xzsj.txt` — nozzle baselines and offsets.
    Nozzle,
    /// `gdsj.txt` — vacuum pressure thresholds.
    Vacuum,
    /// `fzku.txt` — component footprint / package library.
    Footprint,
    /// `贴片机运行参数.txt` — the machine's run parameters: pulse equivalents per axis,
    /// travel limits, the twelve nozzle offsets, purge timing.
    ///
    /// ⚠ **UTF-16, not UTF-8.** The vendor reads it with an explicit
    /// `StreamReader(stream, Encoding.Unicode)`, line 1 is a discarded header, and the
    /// remaining lines are comma-separated and positional — line order *is* the schema.
    /// A re-encoded UTF-8 copy will not load in the original software.
    RunParameters,
}

impl LegacyFile {
    /// The file's name on the legacy host.
    #[must_use]
    pub const fn filename(self) -> &'static str {
        match self {
            LegacyFile::Feeder => "fdsj.txt",
            LegacyFile::Panel => "pbsj.txt",
            LegacyFile::Camera => "xjsj.txt",
            LegacyFile::Nozzle => "xzsj.txt",
            LegacyFile::Vacuum => "gdsj.txt",
            LegacyFile::Footprint => "fzku.txt",
            LegacyFile::RunParameters => "贴片机运行参数.txt",
        }
    }

    /// Every file the migration must read.
    pub const ALL: [LegacyFile; 7] = [
        LegacyFile::Feeder,
        LegacyFile::Panel,
        LegacyFile::Camera,
        LegacyFile::Nozzle,
        LegacyFile::Vacuum,
        LegacyFile::Footprint,
        LegacyFile::RunParameters,
    ];
}

/// Why a piece of the migration is not complete.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum GapKind {
    /// The report summarises the data but does not give every value. The values exist
    /// on the legacy host and must be read from the file.
    DataNotInReport,
    /// The value is present but its unit or scale is not stated, so it cannot be used.
    AmbiguousUnits,
    /// Two parts of the report disagree.
    InternalInconsistency,
    /// The value's meaning is unclear — a column heading that does not match its
    /// contents, a coefficient list with no stated polynomial form.
    AmbiguousSemantics,
    /// The machine's real limit or convention is simply not documented anywhere.
    Undocumented,
}

/// One thing that must be resolved before the migration can be called complete.
///
/// Gaps are data rather than prose so that a migration tool can refuse to freeze a
/// profile while any blocking gap is open, and so the count can be asserted in a test.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MigrationGap {
    /// Which legacy file it concerns.
    pub file: LegacyFile,
    /// The field, in the same `file:field` form used by `ParameterSource`.
    pub field: &'static str,
    /// What kind of gap.
    pub kind: GapKind,
    /// What is wrong.
    pub detail: &'static str,
    /// What action closes it.
    pub resolution: &'static str,
    /// Whether a frozen production profile may be built while this gap is open.
    pub blocks_production: bool,
}

/// One feeder slot's tuned pick position.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct FeederSlotCalibration {
    /// Slot number, 1-based, as in `fdsj.txt`.
    pub slot: StructuralParameter,
    /// Pick X.
    pub x: PhysicalParameter<f64>,
    /// Pick Y.
    pub y: PhysicalParameter<f64>,
    /// Column 5, `角度补偿`: the lane's angle compensation, degrees, signed. Zero on every
    /// lane of the real export. Which way a positive value turns the nozzle on this
    /// machine is unmeasured — see the `fdsj.txt:slot.angle_comp` [`MigrationGap`].
    pub angle_comp: PhysicalParameter<f64>,
    /// Column 6, `取料高度`: the height the vendor software picked at, millimetres in its
    /// own Z frame (`-15` on slots 1-6, `-27` on slot 7). ⚠ Never a live depth: no
    /// conversion from the old Z frame to this host's has been measured.
    pub pick_height_legacy: PhysicalParameter<f64>,
}

/// One nozzle's tuned baseline and offset.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct NozzleCalibration {
    /// Legacy nozzle number (501 / 503 / 505).
    pub nozzle: u16,
    /// Z at which this nozzle touches the board datum.
    pub z_baseline: PhysicalParameter<f64>,
    /// X offset of this nozzle from the gantry reference.
    pub offset_x: PhysicalParameter<f64>,
    /// Y offset of this nozzle from the gantry reference.
    pub offset_y: PhysicalParameter<f64>,
}

/// Camera optical calibration from `xjsj.txt`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct CameraCalibration {
    /// Optical centre X in machine coordinates.
    pub center_x: PhysicalParameter<f64>,
    /// Optical centre Y in machine coordinates.
    pub center_y: PhysicalParameter<f64>,
    /// The three pixel-scale factors the report lists. Which lens, camera or
    /// magnification each belongs to is **not stated** — see the gap list. They are
    /// kept in file order rather than being assigned to cameras by guesswork.
    pub pixel_scales: Vec<PhysicalParameter<f64>>,
    /// Raw X distortion coefficients, in file order. Not `PhysicalParameter`s: without
    /// a stated polynomial form these are not physical scalars with units, they are
    /// opaque numbers, and typing them as physical truth would be a lie about what is
    /// known.
    pub distortion_x_raw: Vec<f64>,
    /// Raw Y distortion coefficients, in file order.
    pub distortion_y_raw: Vec<f64>,
}

/// The panel array from `pbsj.txt` (`拼版数据`).
///
/// **This is not a height-warping grid.** The report described `pbsj.txt` as a
/// "100-point surface matrix"; the real file is 100 board positions in a 10×10 layout,
/// each an X and a Y and nothing else. There are no Z values, so there is no
/// board-height correction to represent — only where each board sits. The full list of
/// positions is parsed by `smt-migration`; this contract-level type carries the bounds
/// and the count, which is what the constraint engine needs to check the array against
/// the workspace.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct PanelArray {
    /// Minimum board X across the array.
    pub x_min: PhysicalParameter<f64>,
    /// Minimum board Y across the array.
    pub y_min: PhysicalParameter<f64>,
    /// Maximum board X across the array.
    pub x_max: PhysicalParameter<f64>,
    /// Maximum board Y across the array.
    pub y_max: PhysicalParameter<f64>,
    /// Number of board positions in the array (100 in the real file).
    pub position_count: StructuralParameter,
}

/// One row of the component footprint library, `fzku.txt`.
///
/// Field names follow the report's column headings even where those headings look
/// wrong, so that the mapping back to the file stays obvious. Where a heading is
/// suspected wrong, that is recorded as a [`MigrationGap`] rather than silently
/// renamed here.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ComponentFootprint {
    /// Package name as written in the file, e.g. `"0603"`, `"TQFP32"`.
    pub package: String,
    /// Column 2. The report labelled it "Head Speed"; the real library confirms it is
    /// the **nozzle number** for the package (501/503/505/507). Named `nozzle` now that
    /// the mislabel is resolved.
    pub nozzle: i64,
    /// 厚度 — the part's thickness, column 3.
    ///
    /// Previously read as a pick delay in seconds. The vendor's own `packaging` table
    /// (`docs/VENDOR-APP-FEATURES.md` §2.7) heads this column 厚度 and puts the two
    /// delays in columns 7 and 8 in milliseconds, which is also why a second delay here
    /// never made sense.
    pub thickness: PhysicalParameter<f64>,
    /// 精校 — whether this package gets the flying-camera fine-alignment pass, column 4.
    ///
    /// Previously read as a vacuum-check flag. It is `False` for 0603, SOT-23 and SO-16
    /// and `True` for the two fine-pitch ICs: fine alignment on where accuracy is worth
    /// the cycle time, off where it is not. As a *vacuum* check the same pattern read as
    /// "this machine deliberately stopped detecting dropped chip parts", which was a
    /// conclusion about the wrong column.
    pub fine_calibration: bool,
    /// 贴片速度 — placement speed. Units unstated — see the gap list.
    pub place_speed_raw: i64,
    /// 取放速度 — pick/place speed. Units unstated.
    pub pick_place_speed_raw: i64,
}

/// Everything the migration knows, plus everything it knows it is missing.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct LegacyCalibrationSnapshot {
    /// Feeder slots documented in the report.
    pub feeders: Vec<FeederSlotCalibration>,
    /// Nozzle calibrations.
    pub nozzles: Vec<NozzleCalibration>,
    /// Camera calibration.
    pub camera: CameraCalibration,
    /// Panel array: board positions from `pbsj.txt`.
    pub panel: PanelArray,
    /// Component footprint library.
    pub footprints: Vec<ComponentFootprint>,
}

/// The machine's pulse equivalents, read from line 2 of `贴片机运行参数.txt`.
///
/// This is the factor each controller converts a commanded distance into steps with —
/// and the host sends the Z one back to the head board (`docs/udp-protocol.md` §10.13),
/// so it is not merely a host-side constant.
///
/// ⚠ Read is not measured. Every field here is
/// [`ValidationState::Unvalidated`]: it is what the vendor's configuration says, and
/// `docs/MEASUREMENT-PROTOCOL.md` still decides what the machine does. A scale that is
/// wrong for this machine, trusted for a lift, is the nozzle driven into the board, and
/// the E-stop that would end that is single-channel, unmonitored, unguarded, and needs a
/// person's hand.
#[derive(Debug, Clone, PartialEq)]
pub struct PulseEquivalents {
    /// X axis, pulses per millimetre — column 0, `Xmc`.
    pub x: PhysicalParameter<f64>,
    /// Y axis, pulses per millimetre — column 1, `Ymc`.
    ///
    /// ⚠ A **separate** field from [`PulseEquivalents::x`] in the vendor's software, and
    /// the jog handlers use one each. On this machine both read 100, so a single scale
    /// happens to be right — by configuration, not by identity.
    pub y: PhysicalParameter<f64>,
    /// Z lifts, pulses per millimetre — column 2, `Zmc`.
    pub z: PhysicalParameter<f64>,
    /// Rotation, pulses per **degree** — column 3, `Amc`, divided by 360.
    pub rotation: PhysicalParameter<f64>,
}

/// Degrees in a full revolution, for the `Amc` column's conversion.
pub const DEGREES_PER_REVOLUTION: f64 = 360.0;

/// The `Amc` column is a whole number of pulses per revolution, so the derived
/// pulses-per-degree inherits `1/360` of a pulse of quantisation.
pub const PULSE_PER_DEGREE_RESOLUTION: f64 = 1.0 / DEGREES_PER_REVOLUTION;

fn pulses_per_mm(value: f64, field: &str) -> Result<PhysicalParameter<f64>, ParameterError> {
    PhysicalParameter::new(
        value,
        Unit::PulsePerMillimeter,
        1.0,
        100_000.0,
        // The file states whole pulses per millimetre.
        0.5,
        ParameterSource::MigratedLegacyCalibration { legacy_field: field.to_owned() },
        ValidationState::Unvalidated,
    )
}

/// The four numbers on line 2 of this machine's `贴片机运行参数.txt`, read from the shop
/// backup on 2026-09-12: `100,100,100,6400,400`.
///
/// ⚠ Read, not measured. Column 0 is independently confirmed by a live X-jog capture and
/// column 3 is self-consistent (90° → exactly 1600 pulses); **column 2, the lift, has no
/// check of any kind**. Every value built from these is `Unvalidated` and stays that way
/// until `docs/MEASUREMENT-PROTOCOL.md` says otherwise.
pub const AS_READ_LINE2: (f64, f64, f64, f64) = (100.0, 100.0, 100.0, 6400.0);

impl PulseEquivalents {
    /// This machine's values as read from its configuration file.
    ///
    /// # Errors
    /// Only if [`AS_READ_LINE2`] is edited to something outside a plausible drive train.
    pub fn as_read() -> Result<Self, ParameterError> {
        let (x, y, z, a) = AS_READ_LINE2;
        Self::from_line2(x, y, z, a)
    }

    /// Build from the four numbers on line 2 of the file, applying the vendor's own
    /// `Amc / 360`.
    ///
    /// # Errors
    /// [`ParameterError`] if any value is outside a plausible drive-train envelope —
    /// notably **zero**, which is what the vendor's own `Double.TryParse(..); pop`
    /// produces from an empty field and then commands every move with.
    pub fn from_line2(
        x_mc: f64,
        y_mc: f64,
        z_mc: f64,
        a_mc_per_revolution: f64,
    ) -> Result<Self, ParameterError> {
        Ok(Self {
            x: pulses_per_mm(x_mc, "贴片机运行参数.txt:line2.Xmc")?,
            y: pulses_per_mm(y_mc, "贴片机运行参数.txt:line2.Ymc")?,
            z: pulses_per_mm(z_mc, "贴片机运行参数.txt:line2.Zmc")?,
            rotation: PhysicalParameter::new(
                a_mc_per_revolution / DEGREES_PER_REVOLUTION,
                Unit::PulsePerDegree,
                1.0 / DEGREES_PER_REVOLUTION,
                100_000.0,
                PULSE_PER_DEGREE_RESOLUTION,
                ParameterSource::MigratedLegacyCalibration {
                    legacy_field: "贴片机运行参数.txt:line2.Amc/360".to_owned(),
                },
                ValidationState::Unvalidated,
            )?,
        })
    }
}

/// Legacy X-axis travel limit from the report, millimetres.
///
/// Independently confirmed 2026-09-12: line 8 column 0 of the machine's own
/// `贴片机运行参数.txt`, under a group box labelled `X负限位` ("X negative limit"), reads
/// exactly this. A document and a configuration file, written by different people for
/// different purposes, agreeing.
pub const LEGACY_X_LIMIT_MM: f64 = -660.0;
/// Legacy Y-axis travel limit from the report, millimetres. Confirmed the same way as
/// [`LEGACY_X_LIMIT_MM`], from column 1 of the same line.
pub const LEGACY_Y_LIMIT_MM: f64 = -430.0;

/// Maximum Z lift stroke, millimetres — line 8 column 2, group box `最大行程`.
///
/// ⚠ **This is a stroke, not a limit, and the difference is not cosmetic.** Columns 0 and
/// 1 of the same line are negative travel limits; columns 2 and 3 are positive maximum
/// strokes. Reading this 100 as "the Z limit" by extending the pattern gets both the sign
/// and the meaning wrong. Line 7 (`初始停止位`) *is* uniform across all four axes; line 8
/// is not, and a row being regular is no evidence about the next row.
pub const LEGACY_Z_MAX_STROKE_MM: f64 = 100.0;

/// ⚠ Neither controller enforces any of these. The vendor's limits are a host-side
/// comparison that blocks the move before the datagram is built, and **no command in any
/// band sends a limit to either board** (`docs/SAFETY-RESIDUALS.md`, confirmed
/// 2026-09-12). Whatever software drives this machine is the only thing standing between a
/// wrong target and a mechanical end stop — there is no layer behind it. Modelled as
/// [`crate::safety_state::SafetyResidual::NoControllerSideTravelLimit`].
pub const TRAVEL_LIMITS_ARE_HOST_SIDE_ONLY: bool = true;

/// Provisional positive travel bound used as the upper end of the X/Y envelopes.
///
/// The report states only the negative limits. The height-warp grid extends to
/// `X = +10.00 mm`, so the positive limit is certainly greater than zero and is
/// otherwise undocumented; this bound exists so parameters can be constructed at all
/// and is recorded as a blocking [`MigrationGap`]. It is not a measurement.
pub const PROVISIONAL_POSITIVE_LIMIT_MM: f64 = 50.0;

/// Quantisation of a two-decimal position in the legacy files: ±0.005 mm.
pub const POSITION_RESOLUTION_MM: f64 = 0.005;
/// Quantisation of a whole-degree angle in the legacy files: ±0.5°.
pub const ANGLE_RESOLUTION_DEG: f64 = 0.5;

fn mm(value: f64, field: &str) -> Result<PhysicalParameter<f64>, ParameterError> {
    PhysicalParameter::migrated_mm(
        value,
        LEGACY_X_LIMIT_MM,
        PROVISIONAL_POSITIVE_LIMIT_MM,
        POSITION_RESOLUTION_MM,
        field,
    )
}

fn small_mm(value: f64, field: &str) -> Result<PhysicalParameter<f64>, ParameterError> {
    // Offsets and baselines live in a much tighter envelope than gantry travel; using
    // the full travel envelope for a nozzle offset would make an absurd value like
    // -400 mm pass validation.
    PhysicalParameter::migrated_mm(value, -100.0, 100.0, POSITION_RESOLUTION_MM, field)
}

fn degrees(value: f64, field: &str) -> Result<PhysicalParameter<f64>, ParameterError> {
    // The report describes R as 0..360 degrees, but every documented pick angle is
    // negative. The envelope admits both conventions; the contradiction is recorded
    // as a gap rather than resolved by picking one.
    PhysicalParameter::new(
        value,
        Unit::Degree,
        -360.0,
        360.0,
        ANGLE_RESOLUTION_DEG,
        ParameterSource::MigratedLegacyCalibration { legacy_field: field.to_owned() },
        ValidationState::Unvalidated,
    )
}

/// Build the snapshot from everything the reverse-engineering report states.
///
/// # Errors
/// [`ParameterError`] only if a constant in this module is edited into an envelope
/// that its own value violates — which is the point of routing every literal through
/// the validating constructor.
pub fn legacy_snapshot() -> Result<LegacyCalibrationSnapshot, ParameterError> {
    // Feeder slots 1..=7 are the only ones given individually. Slots 8..=12 are
    // summarised as a range in the report and are therefore absent here, not
    // interpolated — see the gap list.
    // (slot, x, y, angle compensation, pick height). Column 5 of the real export is the
    // angle compensation (all zero) and column 6 the pick height (-15 / -27 mm). An
    // earlier version of this table read them the other way round — the pick height as a
    // pick angle in degrees — and `smt-migration/tests/real_files.rs` now pins the table
    // to the real export so the swap cannot come back.
    let feeder_rows: [(i64, f64, f64, f64, f64); 7] = [
        (1, -534.04, -405.19, 0.00, -15.0),
        (2, -517.03, -405.16, 0.00, -15.0),
        (3, -499.70, -405.38, 0.00, -15.0),
        (4, -482.34, -405.37, 0.00, -15.0),
        (5, -465.75, -405.53, 0.00, -15.0),
        (6, -449.17, -405.27, 0.00, -15.0),
        (7, -432.18, -405.89, 0.00, -27.0),
    ];
    let mut feeders = Vec::with_capacity(feeder_rows.len());
    for (slot, x, y, angle_comp, pick_height) in feeder_rows {
        feeders.push(FeederSlotCalibration {
            slot: StructuralParameter::new("feeder.slot", slot, 1, 12)?,
            x: mm(x, "fdsj.txt:slot.x")?,
            y: mm(y, "fdsj.txt:slot.y")?,
            angle_comp: degrees(angle_comp, "fdsj.txt:slot.angle_comp")?,
            pick_height_legacy: small_mm(pick_height, "fdsj.txt:slot.pick_height")?,
        });
    }

    let nozzle_rows: [(u16, f64, f64, f64); 3] =
        [(501, -24.4, 0.10, 0.05), (503, -24.0, 0.10, 0.00), (505, -24.5, 0.10, 0.28)];
    let mut nozzles = Vec::with_capacity(nozzle_rows.len());
    for (nozzle, z, ox, oy) in nozzle_rows {
        nozzles.push(NozzleCalibration {
            nozzle,
            z_baseline: small_mm(z, "xzsj.txt:nozzle.z_baseline")?,
            offset_x: small_mm(ox, "xzsj.txt:nozzle.offset_x")?,
            offset_y: small_mm(oy, "xzsj.txt:nozzle.offset_y")?,
        });
    }

    let mut pixel_scales = Vec::new();
    for scale in [1.5_f64, 6.4, 14.4] {
        pixel_scales.push(PhysicalParameter::new(
            scale,
            Unit::MillimeterPerPixel,
            0.0,
            100.0,
            0.05,
            ParameterSource::MigratedLegacyCalibration {
                legacy_field: "xjsj.txt:pixel_scale".to_owned(),
            },
            ValidationState::Unvalidated,
        )?);
    }
    let camera = CameraCalibration {
        center_x: mm(-295.04, "xjsj.txt:center_x")?,
        center_y: mm(-315.55, "xjsj.txt:center_y")?,
        pixel_scales,
        distortion_x_raw: vec![-0.1, 0.0, 1.0, -0.2, 27.4, -0.5],
        distortion_y_raw: vec![14.7, -0.4, 24.5, 0.0, -3.7, 0.0, 6.6, -0.7],
    };

    let panel = PanelArray {
        x_min: mm(-62.37, "pbsj.txt:panel.x_min")?,
        y_min: mm(-297.92, "pbsj.txt:panel.y_min")?,
        x_max: mm(10.00, "pbsj.txt:panel.x_max")?,
        y_max: mm(-212.68, "pbsj.txt:panel.y_max")?,
        position_count: StructuralParameter::new("pbsj.txt:panel.position_count", 100, 1, 10_000)?,
    };

    // package, nozzle, thickness mm, 精校, 贴片速度, 取放速度
    let footprint_rows: [(&str, i64, f64, bool, i64, i64); 5] = [
        ("0603", 503, 0.3, false, 2000, 2000),
        ("SOT-23", 503, 0.3, false, 2000, 2000),
        ("SO-16", 505, 1.0, false, 2000, 2000),
        ("TQFP32", 507, 0.5, true, 500, 500),
        ("STM32F407", 507, 0.5, true, 500, 500),
    ];
    let mut footprints = Vec::with_capacity(footprint_rows.len());
    for (package, nozzle, thickness_mm, fine_calibration, place_speed, pick_place_speed) in
        footprint_rows
    {
        footprints.push(ComponentFootprint {
            package: package.to_owned(),
            nozzle,
            // Thicknesses run 0.3–1.0 mm here; the envelope is generous enough for a tall
            // electrolytic and the uncertainty is half the file's one-decimal quantisation.
            thickness: PhysicalParameter::migrated_mm(
                thickness_mm,
                0.0,
                30.0,
                0.05,
                "fzku.txt:thickness",
            )?,
            fine_calibration,
            place_speed_raw: place_speed,
            pick_place_speed_raw: pick_place_speed,
        });
    }

    Ok(LegacyCalibrationSnapshot { feeders, nozzles, camera, panel, footprints })
}

impl LegacyCalibrationSnapshot {
    /// Every unresolved question this migration has, as data.
    ///
    /// A migration tool must refuse to freeze a production profile while any gap with
    /// `blocks_production` is open. Closing a gap means editing this list *and*
    /// supplying the value — deleting the entry alone is how a known unknown becomes
    /// an unknown unknown.
    #[must_use]
    pub fn gaps(&self) -> Vec<MigrationGap> {
        vec![
            MigrationGap {
                file: LegacyFile::RunParameters,
                field: "贴片机运行参数.txt:line2",
                kind: GapKind::DataNotInReport,
                detail: "The pulse equivalents are READ but not MEASURED. Line 2 of the \
                         machine's own run-parameter file gives 100/100/100 pulses per mm \
                         for X/Y/Z and 6400 pulses per revolution for the rotation, and \
                         column 0 is independently confirmed - the X-jog capture pins it \
                         at exactly 100, and 6400/360 x 90 lands on exactly 1600 pulses \
                         for the vendor's fixed quarter turn. Two cross-checks, and \
                         neither touches the Z lift or says the file matches THIS \
                         machine's drive train today.",
                resolution: "Command a known distance on each axis and measure the travel. \
                             Until then PulseEquivalents stays Unvalidated and no lift is \
                             commanded in millimetres.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::RunParameters,
                field: "贴片机运行参数.txt:line12-14.nozzle_offsets",
                kind: GapKind::AmbiguousSemantics,
                detail: "The twelve nozzle X offsets are not one population. Nozzles 1-8 \
                         have irregular spacing (20.60 to 23.60 mm) and a Y that varies \
                         per nozzle, which is what taught values look like. Nozzles 9-12 \
                         are spaced at exactly 22.00 mm with an IDENTICAL Y to two \
                         decimals, which is what untaught nominal values look like - and \
                         there is a 70.88 mm step between nozzle 8 and nozzle 9 that no \
                         22 mm pitch explains.",
                resolution: "Teach nozzles 9-12 against the flight camera, or confirm with \
                             the vendor that the head really has two groups. Carrying all \
                             twelve at one confidence would let four nominal numbers pass \
                             as calibration.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "fdsj.txt:slot.angle_comp",
                kind: GapKind::AmbiguousSemantics,
                detail: "The contradiction this gap recorded - R spans 0..360 yet every \
                         'pick angle' is negative - was a misreading, and the vendor UI \
                         settles it: this column is headed 角度补偿, an angle COMPENSATION, \
                         which is signed and normally zero. The negative numbers beside it \
                         are the 取料高度 pick-height column. What remains open is only the \
                         R sign convention itself: whether a positive compensation turns \
                         the nozzle clockwise on this machine is still unmeasured.",
                resolution: "Command a known non-zero R angle and observe which way the \
                             nozzle turns. Until then a compensation is carried verbatim \
                             and never applied to a commanded angle.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "fdsj.txt:slot.pitch",
                kind: GapKind::AmbiguousUnits,
                detail: "The report read the 50 in the feeder rows as the pitch. It is not: \
                         that column is 间隔时间, the milliseconds the vendor sleeps between \
                         the frames of a feeder advance (docs/udp-protocol.md section \
                         10.21). The pitch is column 14, 飞达规格, and the real export fills \
                         it on only six lanes (4 on two, 12 on three, 16 on one). Whether \
                         12 and 16 are millimetres of tape pitch or a feeder-spec code is \
                         unconfirmed, and no plan uses the value.",
                resolution: "Read the 飞达规格 box of a lane that shows 12 or 16 in the \
                             vendor software and see what the box offers for that tape.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Camera,
                field: "xjsj.txt:distortion_x/distortion_y",
                kind: GapKind::AmbiguousSemantics,
                detail: "RESOLVED as to model. The loose six/eight coefficients in \
                         xjsj.txt had no stated polynomial form and could not be applied. \
                         The authoritative model is the Halcon `.tup` files, and those are \
                         now decoded: Mark.tup / xz.tup / xz0.tup are each a HALCON \
                         HomMat2D — a well-defined 2×3 affine camera→machine transform \
                         (parsed by `smt_migration::tup`). The ambiguity is gone, so this \
                         no longer blocks a freeze. The values are still MIGRATED, not \
                         freshly validated (a residual, not a blocker).",
                resolution: "Parse the .tup HomMat2D (done: `smt_migration::tup::\
                             parse_hom_mat2d`) and use it as the camera transform; ignore \
                             the xjsj.txt coefficients. Confirm the migrated values with a \
                             fresh camera calibration when the machine is available.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Camera,
                field: "xjsj.txt:pixel_scale",
                kind: GapKind::AmbiguousSemantics,
                detail: "Three scale factors (1.5, 6.4, 14.4 mm/px) are listed with no \
                         mapping to camera, lens or magnification. The machine has two \
                         cameras, so three unassigned scales cannot be allocated by \
                         inspection.",
                resolution: "Image a calibration target of known size on each camera and \
                             measure the scale directly.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Footprint,
                field: "fzku.txt:thickness",
                kind: GapKind::AmbiguousSemantics,
                detail: "Column 3 is 厚度, the part thickness, per the vendor's own \
                         packaging table. The values (0.3 for 0603, 0.5 for an LQFP, 1.0 \
                         for an SO-16) are in the right region for thicknesses but do not \
                         match datasheet figures exactly, so what the machine does with \
                         the number - a place height, a vision expectation, or both - is \
                         not established.",
                resolution: "Change one package's thickness on the legacy machine and \
                             observe which behaviour moves: the Z the nozzle releases at, \
                             or the vision match.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Footprint,
                field: "fzku.txt:place_speed/pick_place_speed",
                kind: GapKind::AmbiguousUnits,
                detail: "Narrowed, not closed. The vendor UI heads these four columns \
                         贴片速度 / 取放速度 / 取料延时 / 放料延时 - two SPEEDS and two \
                         DELAYS - so the pairing this gap once described (2000 and 500 as \
                         two speeds) confused a delay for a speed. The delays are \
                         milliseconds. The unit of the two speeds is still unstated: \
                         steps/s, mm/min and a raw timer reload all remain plausible and \
                         differ by orders of magnitude.",
                resolution: "Capture a Z move on the UDP link at a known commanded speed \
                             and compare against the measured travel time.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Vacuum,
                field: "gdsj.txt:line1",
                kind: GapKind::AmbiguousSemantics,
                detail: "The 156 in gdsj.txt may not be a vacuum threshold at all. The \
                         vendor's rail-width handler writes the PCB rail width INTO \
                         gdsj.txt after commanding the width motor (docs/udp-protocol.md \
                         S10.29), and 156 is a plausible board width in millimetres that \
                         satisfies the vendor's own 'not less than 60 mm' bound. The whole \
                         file is two lines - 156 and False - so there is no second number \
                         to hold the other quantity. Meanwhile the 150 trip value that \
                         this project pairs with 156 is NOT IN THE FILE: it comes from the \
                         legacy report alone. So one reading rests on a report, the other \
                         on the vendor's own binary, and they claim the same line.",
                resolution: "Read which line of gdsj.txt p032oDU5VJ / MFt2KAKgkA write the \
                             width to, and where the vendor reads its vacuum threshold \
                             from. Until then VacuumThresholds::migrated is a number whose \
                             SOURCE is disputed, not merely unvalidated, and no vacuum \
                             interlock may be armed on it.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Vacuum,
                field: "gdsj.txt:small_part_sensitivity",
                kind: GapKind::Undocumented,
                detail: "Whether the 150/156 threshold band can resolve a 0603's seal at \
                         all is not established. If it cannot, a dropped chip part is \
                         undetectable on this machine and that is a product limitation to \
                         state, not a check to leave nominally enabled. (This question was \
                         previously filed against fzku.txt column 4, which turned out to be \
                         the fine-calibration flag, not a vacuum check - the question is \
                         real, its evidence was not.)",
                resolution: "Measure the vacuum ADC with and without a 0603 seated and \
                             compare the difference against the 150/156 band.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Footprint,
                field: "fzku.txt:fine_calibration",
                kind: GapKind::AmbiguousSemantics,
                detail: "Column 4 is 精校, the per-package flying-camera fine-alignment \
                         pass: off for 0603, SOT-23 and SO-16, on for the two fine-pitch \
                         ICs. What the pass actually *does* differently - a second image, \
                         a tighter similarity threshold, a slower approach, or all three - \
                         is not documented, so the flag can be carried but not yet acted \
                         on. (This column was previously migrated as a vacuum-check flag; \
                         see the module docs.)",
                resolution: "Toggle 精校 for one package on the legacy machine and watch \
                             the cycle: whether a second image is taken, and how the cycle \
                             time changes.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Nozzle,
                field: "xzsj.txt:nozzle.identity",
                kind: GapKind::Undocumented,
                detail: "Resolved as to mechanism: xzsj.txt configures the fitted nozzle \
                         PER HEAD (one row per head, 无 = empty). But it is CONFIGURED, not \
                         sensed — no nozzle-ID sensor exists. If the operator fits 505 on a \
                         head the file says carries 503, every placement on that head is \
                         0.28 mm out in Y and 0.5 mm out in Z, silently. This is a standing \
                         residual, not a gap that reading a file closes.",
                resolution: "Treat the fitted nozzle as an unverified operator input; it is \
                             already recorded per placement in evidence::MotionRecord::nozzle. \
                             The only real fix is a nozzle-ID sensor.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Nozzle,
                field: "xzsj.txt:nozzle.offset_reference",
                kind: GapKind::AmbiguousSemantics,
                detail: "Re-framed by the vendor UI, which heads these columns 放料高度 / \
                         X轴偏移 / Y轴偏移 / 吸嘴屏蔽. The ~-24 value this gap called an \
                         ambiguous offset is a PLACE HEIGHT in Z; the real per-head X/Y \
                         offsets are the small millimetre-scale columns beside it (0.1, \
                         0.05, -1.1, 0.28). So the question is no longer 'offset from \
                         what' but 'are these corrections still true', and their reference \
                         is whatever the per-head camera calibration measures against.",
                resolution: "Run the per-head fly-camera calibration (image each nozzle tip \
                             at the camera station, measure its offset from the optical \
                             axis) and compare against these values. They are the seed and \
                             the cross-check; the measurement is the authority.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "workspace.positive_limit",
                kind: GapKind::AmbiguousSemantics,
                detail: "No longer undocumented: the vendor's Axis-parameter form carries \
                         X+axis = 25 mm and Y+axis = 125 mm beside the negative limits, and \
                         they are NOT in the operating-params file, which is why reading \
                         that file alone left them unknown. They are migrated values like \
                         every other - read off a form, never measured by us - so the \
                         provisional envelope must not silently adopt them. Note the \
                         consequence if they are right: X travel is -660..+25, and the \
                         panel array reaching X = +10.00 sits only 15 mm inside it.",
                resolution: "Home each axis to BOTH ends and record the limit-switch \
                             positions; confirm 25 / 125 or replace them.",
                blocks_production: true,
            },
        ]
    }

    /// Gaps that must be closed before a production profile can be frozen.
    #[must_use]
    pub fn blocking_gaps(&self) -> Vec<MigrationGap> {
        self.gaps().into_iter().filter(|g| g.blocks_production).collect()
    }

    /// Whether the migration is complete enough to freeze a production profile.
    ///
    /// Still `false`: the real files closed several gaps, but the genuinely-open ones
    /// (axis positive/Z/R limits, the distortion model, the pixel-scale-to-camera
    /// mapping) remain and each blocks a frozen profile. Expressed as a function so a
    /// build can assert on it.
    #[must_use]
    pub fn is_production_ready(&self) -> bool {
        self.blocking_gaps().is_empty()
    }

    /// The axis envelopes implied by the legacy limits, for the constraint engine.
    ///
    /// Z and R are absent: the report documents no travel limit for either, and
    /// returning a plausible-looking envelope for an axis whose limit is unknown is
    /// exactly the failure mode this whole module is built to avoid.
    #[must_use]
    pub fn documented_axis_limits(&self) -> Vec<(AxisId, f64, f64)> {
        vec![
            (AxisId::X, LEGACY_X_LIMIT_MM, PROVISIONAL_POSITIVE_LIMIT_MM),
            (AxisId::Y, LEGACY_Y_LIMIT_MM, PROVISIONAL_POSITIVE_LIMIT_MM),
        ]
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Line 2 of the machine's own 贴片机运行参数.txt, read from the shop's backup:
    //     100,100,100,6400,400
    // Column 0 is the oracle: the X-jog capture independently pins it at 100.
    const LINE2: (f64, f64, f64, f64) = (100.0, 100.0, 100.0, 6400.0);

    #[test]
    fn the_machines_pulse_equivalents_load_and_the_oracle_agrees() {
        let (x, y, z, a) = LINE2;
        let pe = PulseEquivalents::from_line2(x, y, z, a).unwrap();

        // The independently captured value. Two unrelated kinds of evidence, one number.
        assert!((pe.x.value() - 100.0).abs() < f64::EPSILON);
        // Separate field, same value on this machine -- by configuration, not identity.
        assert!((pe.y.value() - 100.0).abs() < f64::EPSILON);
        assert!((pe.z.value() - 100.0).abs() < f64::EPSILON);

        // 6400 pulses/rev / 360 = 17.77..., and the vendor's fixed 90 degree rotation
        // sends 90 x that = exactly 1600. A round number out of an un-round intermediate
        // is what makes this a confirmation rather than a reading.
        let per_degree = pe.rotation.value();
        assert_eq!((per_degree * 90.0).round() as i64, 1600);

        // Read is not measured. Nothing here may be treated as validated.
        assert_eq!(*pe.x.validation(), ValidationState::Unvalidated);
        assert_eq!(*pe.rotation.validation(), ValidationState::Unvalidated);
    }

    #[test]
    fn a_zero_pulse_equivalent_is_refused() {
        // Double.TryParse(box.Text, out field) zeroes its out on failure and the vendor
        // discards the result, so an empty field silently yields a scale of 0 and every
        // move encodes as zero steps. That value cannot be constructed here.
        let (_, y, z, a) = LINE2;
        assert!(PulseEquivalents::from_line2(0.0, y, z, a).is_err());
        assert!(PulseEquivalents::from_line2(100.0, y, z, 0.0).is_err());
    }

    #[test]
    fn the_run_parameter_file_is_part_of_the_migration() {
        assert!(LegacyFile::ALL.contains(&LegacyFile::RunParameters));
        assert_eq!(LegacyFile::RunParameters.filename(), "贴片机运行参数.txt");
    }

    #[test]
    fn the_snapshot_builds_from_the_report() {
        let s = legacy_snapshot().expect("every literal must satisfy its own envelope");
        assert_eq!(s.feeders.len(), 7, "only slots 1-7 are individually documented");
        assert_eq!(s.nozzles.len(), 3);
        assert_eq!(s.footprints.len(), 5);
        assert_eq!(s.camera.pixel_scales.len(), 3);
    }

    #[test]
    fn every_migrated_value_is_tagged_with_its_legacy_field() {
        let s = legacy_snapshot().expect("valid");
        let slot1 = s.feeders.first().expect("slot 1");
        match slot1.x.source() {
            ParameterSource::MigratedLegacyCalibration { legacy_field } => {
                assert_eq!(legacy_field, "fdsj.txt:slot.x");
            }
            other => panic!("expected a migrated source, got {other:?}"),
        }
    }

    #[test]
    fn nothing_migrated_is_production_grade_until_someone_validates_it() {
        let s = legacy_snapshot().expect("valid");
        for feeder in &s.feeders {
            assert!(!feeder.x.is_production_grade());
            assert!(!feeder.y.is_production_grade());
        }
        for nozzle in &s.nozzles {
            assert!(!nozzle.z_baseline.is_production_grade());
        }
    }

    #[test]
    fn uncertainty_reflects_the_files_resolution_not_zero() {
        let s = legacy_snapshot().expect("valid");
        let slot1 = s.feeders.first().expect("slot 1");
        assert_eq!(slot1.x.uncertainty(), POSITION_RESOLUTION_MM);
        assert!(slot1.x.uncertainty() > 0.0, "zero uncertainty would be a fabricated claim");
    }

    #[test]
    fn the_panel_is_an_xy_array_with_no_z() {
        let s = legacy_snapshot().expect("valid");
        // There is no z_values field to be empty — the panel has no Z. It carries the
        // board-position bounds and a count of 100.
        assert_eq!(s.panel.position_count.value, 100);
        assert!(s.panel.x_max.value() > s.panel.x_min.value());
        assert!(s.panel.y_max.value() > s.panel.y_min.value());
    }

    #[test]
    fn the_migration_is_not_production_ready_and_says_so() {
        let s = legacy_snapshot().expect("valid");
        assert!(!s.is_production_ready());
        assert!(!s.blocking_gaps().is_empty());
    }

    #[test]
    fn every_gap_names_a_file_a_field_and_a_way_to_close_it() {
        let s = legacy_snapshot().expect("valid");
        let gaps = s.gaps();
        assert!(gaps.len() >= 7, "the still-open questions are enumerated, not hidden");
        for gap in gaps {
            assert!(!gap.field.is_empty());
            assert!(!gap.detail.is_empty());
            assert!(
                !gap.resolution.is_empty(),
                "{}: a gap with no resolution is a shrug",
                gap.field
            );
        }
    }

    #[test]
    fn every_legacy_file_is_represented_in_the_migration() {
        let s = legacy_snapshot().expect("valid");
        let gaps = s.gaps();
        // Vacuum (gdsj.txt) and Panel (pbsj.txt) are fully migrated with no open gap;
        // every other legacy file must still appear in the gap list.
        for file in LegacyFile::ALL {
            let covered = gaps.iter().any(|g| g.file == file)
                || file == LegacyFile::Vacuum
                || file == LegacyFile::Panel;
            assert!(covered, "{} is neither migrated nor listed as a gap", file.filename());
        }
    }

    #[test]
    fn only_the_documented_axis_limits_are_offered() {
        let s = legacy_snapshot().expect("valid");
        let limits = s.documented_axis_limits();
        let axes: Vec<AxisId> = limits.iter().map(|(a, _, _)| *a).collect();
        assert_eq!(axes, vec![AxisId::X, AxisId::Y]);
        assert!(
            !axes.contains(&AxisId::Z) && !axes.contains(&AxisId::R),
            "no limit is documented for Z or R; inventing one would be worse than none"
        );
    }

    #[test]
    fn the_seventh_feeder_slots_odd_pick_height_survives_migration() {
        // Slot 7 picks at -27 mm where every other slot picks at -15. That is either a
        // real mechanical difference or a typo in the legacy file, and either way the
        // migration must carry it verbatim rather than "correcting" it.
        let s = legacy_snapshot().expect("valid");
        let slot7 = s.feeders.iter().find(|f| f.slot.value == 7).expect("slot 7");
        assert_eq!(slot7.pick_height_legacy.value(), -27.0);
    }

    #[test]
    fn column_five_is_an_angle_compensation_and_column_six_a_pick_height() {
        // The snapshot once carried the pick height in a `pick_angle` field, in degrees,
        // and the angle compensation in a `z` field. Column 5 (角度补偿) is the angle and
        // column 6 (取料高度) the height; a unit or a tag swapped back fails here.
        let s = legacy_snapshot().expect("valid");
        for f in &s.feeders {
            assert_eq!(f.angle_comp.value(), 0.0, "slot {}: compensation is zero", f.slot.value);
            assert_eq!(f.angle_comp.unit(), Unit::Degree);
            assert!(f.pick_height_legacy.value() < 0.0, "a pick height is below the datum");
            assert_eq!(f.pick_height_legacy.unit(), Unit::Millimeter);
            for (p, field) in [
                (&f.angle_comp, "fdsj.txt:slot.angle_comp"),
                (&f.pick_height_legacy, "fdsj.txt:slot.pick_height"),
            ] {
                match p.source() {
                    ParameterSource::MigratedLegacyCalibration { legacy_field } => {
                        assert_eq!(legacy_field, field);
                    }
                    other => panic!("expected a migrated source, got {other:?}"),
                }
            }
        }
    }

    #[test]
    fn the_feeder_pitch_gap_does_not_mistake_the_interval_for_a_pitch() {
        let s = legacy_snapshot().expect("valid");
        let gap = s
            .gaps()
            .into_iter()
            .find(|g| g.field == "fdsj.txt:slot.pitch")
            .expect("the pitch gap is still listed");
        assert!(gap.detail.contains("间隔时间"), "the 50 is the interval column");
        assert!(gap.detail.contains("飞达规格"), "the pitch is the 飞达规格 column");
        assert!(!gap.blocks_production, "no plan uses the pitch");
    }

    #[test]
    fn footprint_column_three_is_a_thickness_and_column_four_is_fine_calibration() {
        let s = legacy_snapshot().expect("valid");
        let chip = s.footprints.iter().find(|f| f.package == "0603").expect("0603");
        assert_eq!(chip.thickness.value(), 0.3);
        assert_eq!(chip.thickness.unit(), Unit::Millimeter, "a thickness, not a delay");
        assert!(!chip.fine_calibration, "chips skip the flying-camera pass");

        let ic = s.footprints.iter().find(|f| f.package == "TQFP32").expect("TQFP32");
        assert_eq!(ic.thickness.value(), 0.5);
        assert!(ic.fine_calibration, "fine-pitch ICs get it — the accuracy/cycle-time trade");
    }

    #[test]
    fn the_fine_calibration_flag_is_still_an_open_question_not_a_settled_one() {
        let s = legacy_snapshot().expect("valid");
        let gaps = s.gaps();
        assert!(
            gaps.iter().any(|g| g.field == "fzku.txt:fine_calibration"),
            "carrying the flag is not the same as knowing what it does"
        );
        assert!(
            gaps.iter().any(|g| g.field == "gdsj.txt:small_part_sensitivity"),
            "the vacuum question survives being re-filed away from the wrong column"
        );
        assert!(
            !gaps.iter().any(|g| g.field == "fzku.txt:vacuum_check"),
            "the gap that was reasoning from a mis-read column must be gone"
        );
    }
}
