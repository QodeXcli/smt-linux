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
//! # This module is a *plan*, not a completed migration
//!
//! What is encoded here is everything the reverse-engineering report actually states.
//! The report is a summary; the authoritative source is the files themselves on the
//! legacy Windows host. [`LegacyCalibrationSnapshot::gaps`] enumerates, as data, every
//! place where the report is incomplete, ambiguous, or internally inconsistent — and
//! there are more of those than the report's confident formatting suggests. Each gap
//! names what must be done to close it. Nothing in this module guesses a value it does
//! not have: a missing number is a [`MigrationGap`], never a plausible default.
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
    /// `pbsj.txt` — PCB table height-warping grid.
    HeightWarp,
    /// `xjsj.txt` — camera optical centre, pixel scale, distortion coefficients.
    Camera,
    /// `xzsj.txt` — nozzle baselines and offsets.
    Nozzle,
    /// `gdsj.txt` — vacuum pressure thresholds.
    Vacuum,
    /// `fzku.txt` — component footprint / package library.
    Footprint,
}

impl LegacyFile {
    /// The file's name on the legacy host.
    #[must_use]
    pub const fn filename(self) -> &'static str {
        match self {
            LegacyFile::Feeder => "fdsj.txt",
            LegacyFile::HeightWarp => "pbsj.txt",
            LegacyFile::Camera => "xjsj.txt",
            LegacyFile::Nozzle => "xzsj.txt",
            LegacyFile::Vacuum => "gdsj.txt",
            LegacyFile::Footprint => "fzku.txt",
        }
    }

    /// Every file the migration must read.
    pub const ALL: [LegacyFile; 6] = [
        LegacyFile::Feeder,
        LegacyFile::HeightWarp,
        LegacyFile::Camera,
        LegacyFile::Nozzle,
        LegacyFile::Vacuum,
        LegacyFile::Footprint,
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
    /// Pick Z. Zero in every documented slot, which is itself suspicious — see the
    /// corresponding [`MigrationGap`].
    pub z: PhysicalParameter<f64>,
    /// Nozzle rotation applied at pick.
    pub pick_angle: PhysicalParameter<f64>,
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

/// The PCB table height-warping grid from `pbsj.txt`.
///
/// The report gives the grid's extent and point count but **not its 100 Z values**,
/// which are the entire content. This type therefore models the grid's shape with an
/// explicitly empty value set, so that no downstream code can mistake "we know the
/// bounds" for "we have the surface".
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct HeightWarpGrid {
    /// X of the first grid corner.
    pub x_min: PhysicalParameter<f64>,
    /// Y of the first grid corner.
    pub y_min: PhysicalParameter<f64>,
    /// X of the opposite grid corner.
    pub x_max: PhysicalParameter<f64>,
    /// Y of the opposite grid corner.
    pub y_max: PhysicalParameter<f64>,
    /// Number of surface points the report attributes to the grid.
    pub point_count: StructuralParameter,
    /// The Z values, in row-major order. **Empty until extracted from the legacy
    /// file.** A grid with no Z values must never be used to correct a placement.
    pub z_values: Vec<PhysicalParameter<f64>>,
}

impl HeightWarpGrid {
    /// Whether this grid carries enough data to be used for height correction.
    #[must_use]
    pub fn is_usable(&self) -> bool {
        !self.z_values.is_empty()
            && i64::try_from(self.z_values.len()).is_ok_and(|n| n == self.point_count.value)
    }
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
    /// The column headed "Head Speed", whose values (503, 505, 500) look far more like
    /// the nozzle numbers in `xzsj.txt` than like any speed. Carried as a raw integer
    /// pending confirmation — see the gap list.
    pub head_speed_raw: i64,
    /// Pick delay before the part is considered seated.
    pub pick_delay: PhysicalParameter<f64>,
    /// Whether the vacuum interlock is checked for this package. Note that it is
    /// `False` for chip packages in the legacy library, meaning a dropped 0603 was
    /// historically not detected at all.
    pub vacuum_check: bool,
    /// The column headed "Z-Pick Speed". Units unstated — see the gap list.
    pub z_pick_speed_raw: i64,
    /// The column headed "Z-Place Speed". Units unstated.
    pub z_place_speed_raw: i64,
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
    /// Height-warping grid (shape only until extracted).
    pub height_warp: HeightWarpGrid,
    /// Component footprint library.
    pub footprints: Vec<ComponentFootprint>,
}

/// Legacy X-axis travel limit from the report, millimetres.
pub const LEGACY_X_LIMIT_MM: f64 = -660.0;
/// Legacy Y-axis travel limit from the report, millimetres.
pub const LEGACY_Y_LIMIT_MM: f64 = -430.0;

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

fn seconds_as_ms(value_s: f64, field: &str) -> Result<PhysicalParameter<f64>, ParameterError> {
    PhysicalParameter::new(
        value_s * 1000.0,
        Unit::Millisecond,
        0.0,
        5_000.0,
        50.0, // one half of the file's 0.1 s quantisation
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
    for (slot, x, y, z, angle) in feeder_rows {
        feeders.push(FeederSlotCalibration {
            slot: StructuralParameter::new("feeder.slot", slot, 1, 12)?,
            x: mm(x, "fdsj.txt:slot.x")?,
            y: mm(y, "fdsj.txt:slot.y")?,
            z: mm(z, "fdsj.txt:slot.z")?,
            pick_angle: degrees(angle, "fdsj.txt:slot.pick_angle")?,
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

    let height_warp = HeightWarpGrid {
        x_min: mm(-62.37, "pbsj.txt:grid.x_min")?,
        y_min: mm(-212.68, "pbsj.txt:grid.y_min")?,
        x_max: mm(10.00, "pbsj.txt:grid.x_max")?,
        y_max: mm(-297.92, "pbsj.txt:grid.y_max")?,
        point_count: StructuralParameter::new("pbsj.txt:grid.point_count", 100, 1, 10_000)?,
        // Deliberately empty: the report does not contain the surface.
        z_values: Vec::new(),
    };

    let footprint_rows: [(&str, i64, f64, bool, i64, i64); 5] = [
        ("0603", 503, 0.3, false, 2000, 2000),
        ("SOT-23", 503, 0.3, false, 2000, 2000),
        ("SO-16", 505, 1.0, false, 2000, 2000),
        ("TQFP32", 500, 1.5, true, 500, 500),
        ("STM32F407", 500, 1.5, true, 500, 500),
    ];
    let mut footprints = Vec::with_capacity(footprint_rows.len());
    for (package, head_speed_raw, delay_s, vacuum_check, zp, zpl) in footprint_rows {
        footprints.push(ComponentFootprint {
            package: package.to_owned(),
            head_speed_raw,
            pick_delay: seconds_as_ms(delay_s, "fzku.txt:pick_delay")?,
            vacuum_check,
            z_pick_speed_raw: zp,
            z_place_speed_raw: zpl,
        });
    }

    Ok(LegacyCalibrationSnapshot { feeders, nozzles, camera, height_warp, footprints })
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
                file: LegacyFile::HeightWarp,
                field: "pbsj.txt:grid.z_values",
                kind: GapKind::DataNotInReport,
                detail: "The report gives the grid's corners and a point count of 100 but \
                         none of the 100 Z values, which are its entire content. Board \
                         height correction is impossible without them.",
                resolution: "Read pbsj.txt from the legacy host and populate \
                             HeightWarpGrid::z_values in row-major order; confirm the row/\
                             column order against a known-tilted board before trusting it.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "fdsj.txt:slot[8..=12]",
                kind: GapKind::DataNotInReport,
                detail: "Slots 8-12 are summarised as an X range (-415.00 to -330.00) \
                         rather than listed. Interpolating them would place parts using \
                         invented coordinates.",
                resolution: "Read the individual slot rows from fdsj.txt.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "fdsj.txt:slot.pick_angle",
                kind: GapKind::InternalInconsistency,
                detail: "The report describes the R axis as spanning 0 to 360 degrees, but \
                         every documented pick angle is negative (-15, -27). Either R is \
                         signed, or the pick angle is not an R position.",
                resolution: "Command a known R angle on the legacy machine and log the \
                             resulting frame; determine the sign convention empirically.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "fdsj.txt:slot.z",
                kind: GapKind::AmbiguousSemantics,
                detail: "Pick Z is 0.00 for every documented slot, while the nozzle \
                         baselines in xzsj.txt are around -24 mm. Slot Z is therefore \
                         probably an offset from the nozzle baseline rather than an \
                         absolute Z, but the report does not say so.",
                resolution: "Confirm against the legacy software's pick sequence, or by \
                             logging the Z setpoint it transmits for a slot pick.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "fdsj.txt:slot.pitch",
                kind: GapKind::AmbiguousUnits,
                detail: "Pitch is given as 50 with the column headed 'Pitch (mm)'. Slot \
                         centres are ~17 mm apart and standard tape pitches are 2/4/8 mm, \
                         so 50 mm is not a tape pitch. The value is likely in 0.1 mm units \
                         or is a feed step count.",
                resolution: "Compare against the CMD_FEEDER_TRIGGER payload the legacy \
                             software sends for a known tape.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Camera,
                field: "xjsj.txt:distortion_x/distortion_y",
                kind: GapKind::AmbiguousSemantics,
                detail: "Six X coefficients and eight Y coefficients are listed with no \
                         stated polynomial form, no variable ordering, and no units. A \
                         coefficient list without its model cannot be applied; magnitudes \
                         spanning 0.0 to 27.4 suggest mixed terms.",
                resolution: "Recover the distortion model from the legacy .NET assembly, or \
                             abandon these coefficients and re-run a fresh camera \
                             calibration on the new software. The latter is likely faster \
                             and produces a validated result rather than a migrated one.",
                blocks_production: true,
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
                field: "fzku.txt:head_speed",
                kind: GapKind::AmbiguousSemantics,
                detail: "The column headed 'Head Speed' holds 503, 505 and 500 - values \
                         that match the nozzle numbers in xzsj.txt (501/503/505) far better \
                         than any speed. Reading a nozzle selection as a speed would drive \
                         the head at a nonsensical rate.",
                resolution: "Check whether each package's value corresponds to the nozzle \
                             the legacy machine actually fits for it. Note 500 is not among \
                             the known nozzle numbers, so a third meaning is possible.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Footprint,
                field: "fzku.txt:pick_delay",
                kind: GapKind::InternalInconsistency,
                detail: "The library gives 0.3 s for chip packages while the report's prose \
                         states 200 ms for the same packages. One of the two is wrong, and \
                         a pick delay that is too short drops parts.",
                resolution: "Take fzku.txt as authoritative over the prose, but confirm by \
                             timing an actual pick on the legacy machine.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Footprint,
                field: "fzku.txt:z_pick_speed/z_place_speed",
                kind: GapKind::AmbiguousUnits,
                detail: "Speeds of 2000 and 500 are given with no unit. Steps/s, mm/min and \
                         a raw timer reload value are all plausible and differ by orders of \
                         magnitude.",
                resolution: "Derive from the CMD_MOVE_AXIS payload the legacy software \
                             transmits, together with the drive's steps-per-mm setting.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Footprint,
                field: "fzku.txt:vacuum_check",
                kind: GapKind::AmbiguousSemantics,
                detail: "Vacuum checking is disabled for every chip package in the legacy \
                         library, so a dropped 0603 was historically undetected. This may be \
                         deliberate (the sensor cannot resolve a small part's seal) or may be \
                         accumulated neglect.",
                resolution: "Measure the vacuum ADC with and without a 0603 seated. If the \
                             difference clears the 150/156 band, enable the check; if not, \
                             record that small-part drop detection is impossible with this \
                             sensor and treat it as a product limitation.",
                blocks_production: false,
            },
            MigrationGap {
                file: LegacyFile::Nozzle,
                field: "xzsj.txt:nozzle.identity",
                kind: GapKind::Undocumented,
                detail: "Three nozzles are calibrated with Z baselines spanning 0.5 mm and \
                         Y offsets spanning 0.28 mm, but nothing in the report describes how \
                         the machine knows which nozzle is fitted. No nozzle-ID sensor \
                         appears in the hardware inventory. If the operator fits 505 while \
                         the program believes 503, every placement is 0.28 mm out in Y and \
                         0.5 mm out in Z, silently.",
                resolution: "Determine whether the legacy software asks the operator, infers \
                             it from the program, or reads a sensor. If it is trusted operator \
                             entry, treat the fitted nozzle as an unverified input and record \
                             it in the provenance record as such (it already is: \
                             MotionRecord::nozzle).",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Nozzle,
                field: "xzsj.txt:nozzle.offset_reference",
                kind: GapKind::AmbiguousSemantics,
                detail: "The X/Y offsets are given without stating what they are offsets \
                         from - the gantry origin, the head centreline, or the camera optical \
                         axis. All three are plausible and they differ by millimetres.",
                resolution: "Place a part with each nozzle at the same commanded coordinate \
                             and measure the difference; the offset reference falls out of \
                             the result.",
                blocks_production: true,
            },
            MigrationGap {
                file: LegacyFile::Feeder,
                field: "workspace.positive_limit",
                kind: GapKind::Undocumented,
                detail: "Only the negative travel limits are documented (X -660.00, \
                         Y -430.00). The height-warp grid reaches X = +10.00, so the positive \
                         limit is above zero and otherwise unknown. Parameter envelopes here \
                         use a provisional +50 mm bound that is not a measurement.",
                resolution: "Home each axis and record the limit-switch positions at both \
                             ends of travel.",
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
    /// Currently `false`, and will remain so until the legacy files themselves are
    /// read. That is the honest state of this migration, and it is expressed as a
    /// function rather than a comment so that a build can assert on it.
    #[must_use]
    pub fn is_production_ready(&self) -> bool {
        self.blocking_gaps().is_empty() && self.height_warp.is_usable()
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
    fn the_height_warp_grid_is_not_usable_until_its_z_values_are_extracted() {
        let s = legacy_snapshot().expect("valid");
        assert!(s.height_warp.z_values.is_empty());
        assert!(
            !s.height_warp.is_usable(),
            "knowing the grid's corners is not the same as having the surface"
        );
    }

    #[test]
    fn a_partially_filled_grid_is_still_unusable() {
        let mut s = legacy_snapshot().expect("valid");
        s.height_warp.z_values =
            vec![PhysicalParameter::migrated_mm(0.01, -5.0, 5.0, 0.005, "pbsj.txt:grid.z")
                .expect("valid")];
        assert!(!s.height_warp.is_usable(), "1 of 100 points is not a surface");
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
        assert!(gaps.len() >= 14, "the report has more holes than its formatting suggests");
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
        // gdsj.txt is the one file fully migrated already, in
        // `pneumatic::VacuumThresholds::from_legacy`, so it is the only file allowed to
        // have no open gap.
        for file in LegacyFile::ALL {
            let covered = gaps.iter().any(|g| g.file == file) || file == LegacyFile::Vacuum;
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
    fn the_seventh_feeder_slots_odd_pick_angle_survives_migration() {
        // Slot 7 is -27 degrees where every other slot is -15. That is either a real
        // mechanical difference or a typo in the legacy file, and either way the
        // migration must carry it verbatim rather than "correcting" it.
        let s = legacy_snapshot().expect("valid");
        let slot7 = s.feeders.iter().find(|f| f.slot.value == 7).expect("slot 7");
        assert_eq!(slot7.pick_angle.value(), -27.0);
    }

    #[test]
    fn footprint_pick_delays_are_carried_in_milliseconds() {
        let s = legacy_snapshot().expect("valid");
        let chip = s.footprints.iter().find(|f| f.package == "0603").expect("0603");
        assert_eq!(chip.pick_delay.value(), 300.0);
        assert_eq!(chip.pick_delay.unit(), Unit::Millisecond);
        let ic = s.footprints.iter().find(|f| f.package == "TQFP32").expect("TQFP32");
        assert_eq!(ic.pick_delay.value(), 1500.0);
        assert!(ic.vacuum_check, "IC packages check vacuum; chip packages historically did not");
    }
}
