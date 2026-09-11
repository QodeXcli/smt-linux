//! Matrix trays and bulk trays: the part sources that are not tape.
//!
//! Tape feeders alone cannot run a real job. ICs arrive in JEDEC trays and loose parts
//! arrive in bulk trays, and the vendor software has a whole tab for each
//! (`docs/VENDOR-APP-FEATURES.md` §3.5, §3.8) that the rewrite had nothing for. A job
//! with one QFN in a tray was, until this module, unrunnable.
//!
//! # Why four corners and not two
//!
//! The vendor UI teaches **four corners** of a matrix tray and then a `dir-x × dir-y`
//! cell count. Four is not redundancy: a tray dropped into a nest sits at a small angle
//! and is very slightly trapezoidal to the machine's axes. Two corners can only describe
//! a rectangle square to X and Y; four describe the quadrilateral the tray actually
//! occupies, and [`MatrixTray::cell`] bilinearly interpolates inside it. On a 0.5 mm
//! pitch BGA the difference between those two models is the difference between a placed
//! part and a bridged one.
//!
//! So [`TrayCorners`] requires all four, and there is deliberately no two-corner
//! constructor to fall back to.
//!
//! # What a bulk tray is, and why its pick point is `Option`
//!
//! A bulk tray is loose parts scattered on a plate. There is no grid: the machine
//! photographs the plate, matches a template, and picks whatever it found. So a
//! [`BulkTray`] carries a **search region** and a template name, and its pick points come
//! from vision at run time — [`BulkTray::pick_point`] is `None` until vision supplies
//! one, and never a centre coordinate standing in for a part that has not been located.
//!
//! Authoring the template itself (抓拍 → 设置模板中心点 → 擦除特征 → 创建模板) is a
//! vision-crate job and needs the Halcon binding; this module models the data that
//! routine produces and consumes, not the routine.
//!
//! # ⚠ Safety
//!
//! A tray sits inside the work envelope and a taught corner is a coordinate the gantry
//! will drive to. Nothing here checks that a corner is reachable or that the tray nest is
//! where it was last time — that is a limits and calibration question. And nothing here
//! stops anything: this machine's only automatic stop is a person's hand on the E-stop,
//! single channel, no guard interlock (`docs/SAFETY-RESIDUALS.md`).

use std::collections::BTreeSet;

/// Where a part comes from.
///
/// The planner resolves a pick against one of these rather than assuming every feeder
/// number is a tape lane.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PartSource {
    /// A tape feeder lane, by its number in the feeder table.
    TapeFeeder(i64),
    /// A cell of a matrix tray.
    TrayCell {
        /// Which tray.
        tray: u8,
        /// Zero-based row.
        row: u16,
        /// Zero-based column.
        col: u16,
    },
    /// A part located by vision on a bulk tray.
    Bulk {
        /// Which bulk tray.
        tray: u8,
    },
}

/// The four taught corners of a matrix tray, in machine millimetres.
///
/// Named by grid position, not by compass direction: `first_last` is the corner at
/// row 0, column *last*. Which way that is on the machine depends on how the tray was
/// loaded, and this type does not guess.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct TrayCorners {
    /// Row 0, column 0 — the cell the tray starts at.
    pub first_first: (f64, f64),
    /// Row 0, last column.
    pub first_last: (f64, f64),
    /// Last row, column 0.
    pub last_first: (f64, f64),
    /// Last row, last column.
    pub last_last: (f64, f64),
}

/// Why a tray could not be built or picked from.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TrayError {
    /// A tray with no cells in one direction.
    EmptyGrid,
    /// A corner coordinate is not finite.
    NonFiniteCorner,
    /// The requested cell is outside the grid.
    CellOutOfRange {
        /// Requested row.
        row: u16,
        /// Requested column.
        col: u16,
    },
    /// The cell has already been picked from.
    CellAlreadyTaken {
        /// The row.
        row: u16,
        /// The column.
        col: u16,
    },
    /// The tray is flagged abnormal and must not be picked from.
    TrayAbnormal(u8),
    /// Every cell has been taken.
    TrayExhausted(u8),
}

/// A matrix tray: a grid of identical parts in a nest.
#[derive(Debug, Clone, PartialEq)]
pub struct MatrixTray {
    /// Tray number as the vendor UI numbers them, 1-based.
    pub id: u8,
    /// The part in it.
    pub part: String,
    /// Its package.
    pub package: String,
    /// The four taught corners.
    pub corners: TrayCorners,
    /// Cells across (the vendor's `dir-x`).
    pub cols: u16,
    /// Cells down (`dir-y`).
    pub rows: u16,
    /// Pick height, machine millimetres.
    pub pick_z_mm: f64,
    /// Part thickness, millimetres — used to work out the place height.
    pub thickness_mm: f64,
    /// 芯片角度 — the angle the parts sit at in the tray, degrees. Added to the
    /// placement's own rotation; not folded into it here.
    pub chip_angle_deg: f64,
    /// The vendor's abnormal flag: the tray is present but must not be used.
    pub abnormal: bool,
    /// Cells already picked, as `row * cols + col`.
    taken: BTreeSet<u32>,
}

impl MatrixTray {
    /// Build a tray from its taught corners and cell counts.
    ///
    /// # Errors
    ///
    /// [`TrayError::EmptyGrid`] for a zero row or column count;
    /// [`TrayError::NonFiniteCorner`] if any taught coordinate is not finite.
    #[allow(clippy::too_many_arguments)]
    pub fn new(
        id: u8,
        part: impl Into<String>,
        package: impl Into<String>,
        corners: TrayCorners,
        cols: u16,
        rows: u16,
        pick_z_mm: f64,
        thickness_mm: f64,
        chip_angle_deg: f64,
    ) -> Result<Self, TrayError> {
        if cols == 0 || rows == 0 {
            return Err(TrayError::EmptyGrid);
        }
        for (x, y) in
            [corners.first_first, corners.first_last, corners.last_first, corners.last_last]
        {
            if !x.is_finite() || !y.is_finite() {
                return Err(TrayError::NonFiniteCorner);
            }
        }
        Ok(Self {
            id,
            part: part.into(),
            package: package.into(),
            corners,
            cols,
            rows,
            pick_z_mm,
            thickness_mm,
            chip_angle_deg,
            abnormal: false,
            taken: BTreeSet::new(),
        })
    }

    /// Total cells.
    #[must_use]
    pub const fn capacity(&self) -> u32 {
        self.rows as u32 * self.cols as u32
    }

    /// Cells not yet picked from.
    #[must_use]
    pub fn remaining(&self) -> u32 {
        self.capacity().saturating_sub(u32::try_from(self.taken.len()).unwrap_or(u32::MAX))
    }

    /// The machine coordinate of one cell.
    ///
    /// Bilinear interpolation between the four taught corners, so a tray that sits at an
    /// angle in its nest still yields correct cell centres. A single-row or single-column
    /// tray degenerates cleanly: with one column, every cell sits on the first-column
    /// edge rather than dividing by zero.
    ///
    /// # Errors
    ///
    /// [`TrayError::CellOutOfRange`] if the cell is outside the grid.
    pub fn cell(&self, row: u16, col: u16) -> Result<(f64, f64), TrayError> {
        if row >= self.rows || col >= self.cols {
            return Err(TrayError::CellOutOfRange { row, col });
        }
        // A one-wide grid has no span to interpolate across; u = 0 puts every cell on the
        // taught first-column edge, which is where the single column actually is.
        let u = if self.cols > 1 { f64::from(col) / f64::from(self.cols - 1) } else { 0.0 };
        let v = if self.rows > 1 { f64::from(row) / f64::from(self.rows - 1) } else { 0.0 };
        let lerp = |a: f64, b: f64, t: f64| a + (b - a) * t;
        let top_x = lerp(self.corners.first_first.0, self.corners.first_last.0, u);
        let top_y = lerp(self.corners.first_first.1, self.corners.first_last.1, u);
        let bottom_x = lerp(self.corners.last_first.0, self.corners.last_last.0, u);
        let bottom_y = lerp(self.corners.last_first.1, self.corners.last_last.1, u);
        Ok((lerp(top_x, bottom_x, v), lerp(top_y, bottom_y, v)))
    }

    /// Whether a cell has been picked from.
    #[must_use]
    pub fn is_taken(&self, row: u16, col: u16) -> bool {
        self.taken.contains(&self.index(row, col))
    }

    /// Mark a cell taken, e.g. when restoring state from a part-finished job.
    ///
    /// # Errors
    ///
    /// [`TrayError::CellOutOfRange`] or [`TrayError::CellAlreadyTaken`].
    pub fn mark_taken(&mut self, row: u16, col: u16) -> Result<(), TrayError> {
        if row >= self.rows || col >= self.cols {
            return Err(TrayError::CellOutOfRange { row, col });
        }
        if !self.taken.insert(self.index(row, col)) {
            return Err(TrayError::CellAlreadyTaken { row, col });
        }
        Ok(())
    }

    /// Take the next cell in row-major order, returning where it is.
    ///
    /// Row-major because that is the order the vendor's per-tray coordinate list runs in,
    /// and an operator watching the machine work along a tray row by row can see at a
    /// glance whether it is where they think it is.
    ///
    /// # Errors
    ///
    /// [`TrayError::TrayAbnormal`] if the tray is flagged, [`TrayError::TrayExhausted`]
    /// when every cell has been taken.
    pub fn take_next(&mut self) -> Result<(PartSource, (f64, f64)), TrayError> {
        if self.abnormal {
            return Err(TrayError::TrayAbnormal(self.id));
        }
        for row in 0..self.rows {
            for col in 0..self.cols {
                if self.is_taken(row, col) {
                    continue;
                }
                let point = self.cell(row, col)?;
                self.mark_taken(row, col)?;
                return Ok((PartSource::TrayCell { tray: self.id, row, col }, point));
            }
        }
        Err(TrayError::TrayExhausted(self.id))
    }

    const fn index(&self, row: u16, col: u16) -> u32 {
        row as u32 * self.cols as u32 + col as u32
    }
}

/// A bulk tray: loose parts on a plate, located by vision.
#[derive(Debug, Clone, PartialEq)]
pub struct BulkTray {
    /// Tray number, 1-based.
    pub id: u8,
    /// The part on it.
    pub part: String,
    /// Its package.
    pub package: String,
    /// Pick height, machine millimetres.
    pub pick_z_mm: f64,
    /// Part thickness, millimetres.
    pub thickness_mm: f64,
    /// The plate's centre, machine millimetres — where the camera is sent to look.
    pub centre_mm: (f64, f64),
    /// Half-extent of the search region, millimetres, X then Y.
    pub search_half_extent_mm: (f64, f64),
    /// The vision template that matches this part, by name. The template itself lives in
    /// the vision layer.
    pub template: Option<String>,
    /// 不贴片 — the operator has switched this tray out of the job.
    pub do_not_place: bool,
    /// The most recent vision hit, if one is current.
    located: Option<(f64, f64, f64)>,
}

impl BulkTray {
    /// A bulk tray with nothing located yet.
    #[must_use]
    pub fn new(
        id: u8,
        part: impl Into<String>,
        package: impl Into<String>,
        centre_mm: (f64, f64),
        search_half_extent_mm: (f64, f64),
    ) -> Self {
        Self {
            id,
            part: part.into(),
            package: package.into(),
            pick_z_mm: 0.0,
            thickness_mm: 0.0,
            centre_mm,
            search_half_extent_mm,
            template: None,
            do_not_place: false,
            located: None,
        }
    }

    /// Record a part vision found, as `(x_mm, y_mm, angle_deg)`.
    ///
    /// Rejected if it falls outside the taught search region: a match that far out is a
    /// mis-match, and driving a nozzle to it is how a head hits the plate edge.
    ///
    /// # Errors
    ///
    /// [`TrayError::CellOutOfRange`] — reused here to mean "outside the search region",
    /// with the row and column both zero, because a bulk tray has no grid.
    pub fn record_vision_hit(
        &mut self,
        x_mm: f64,
        y_mm: f64,
        angle_deg: f64,
    ) -> Result<(), TrayError> {
        if !x_mm.is_finite() || !y_mm.is_finite() || !angle_deg.is_finite() {
            return Err(TrayError::NonFiniteCorner);
        }
        let dx = (x_mm - self.centre_mm.0).abs();
        let dy = (y_mm - self.centre_mm.1).abs();
        if dx > self.search_half_extent_mm.0 || dy > self.search_half_extent_mm.1 {
            return Err(TrayError::CellOutOfRange { row: 0, col: 0 });
        }
        self.located = Some((x_mm, y_mm, angle_deg));
        Ok(())
    }

    /// Where the next bulk part is, if vision has found one.
    ///
    /// ⚠ `None` means "vision has not located a part", never "pick from the centre of the
    /// plate". A bulk tray's centre is where the camera looks, not where a part is.
    #[must_use]
    pub const fn pick_point(&self) -> Option<(f64, f64, f64)> {
        self.located
    }

    /// Consume the located part, so the next pick needs a fresh vision hit.
    pub const fn consume_located(&mut self) {
        self.located = None;
    }

    /// Whether this tray can supply a part right now.
    #[must_use]
    pub const fn admits_pick(&self) -> bool {
        !self.do_not_place && self.template.is_some() && self.located.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A 4×3 tray, taught square to the axes: 30 mm across, 20 mm down.
    fn square_tray() -> MatrixTray {
        MatrixTray::new(
            1,
            "STM32F407",
            "LQFP100",
            TrayCorners {
                first_first: (-100.0, -200.0),
                first_last: (-70.0, -200.0),
                last_first: (-100.0, -180.0),
                last_last: (-70.0, -180.0),
            },
            4,
            3,
            -15.0,
            1.4,
            0.0,
        )
        .expect("valid tray")
    }

    #[test]
    fn the_four_corners_are_the_cells_they_were_taught_as() {
        let t = square_tray();
        assert_eq!(t.cell(0, 0).expect("in range"), (-100.0, -200.0));
        assert_eq!(t.cell(0, 3).expect("in range"), (-70.0, -200.0));
        assert_eq!(t.cell(2, 0).expect("in range"), (-100.0, -180.0));
        assert_eq!(t.cell(2, 3).expect("in range"), (-70.0, -180.0));
    }

    #[test]
    fn cells_divide_the_taught_span_evenly() {
        let t = square_tray();
        let (x, y) = t.cell(1, 1).expect("in range");
        assert!((x - -90.0).abs() < 1e-9, "x was {x}");
        assert!((y - -190.0).abs() < 1e-9, "y was {y}");
    }

    #[test]
    fn a_tray_taught_at_an_angle_is_interpolated_not_squared_off() {
        // The tray sits rotated in its nest: the far edge is 2 mm further down.
        let t = MatrixTray::new(
            2,
            "QFN",
            "QFN32",
            TrayCorners {
                first_first: (0.0, 0.0),
                first_last: (30.0, 2.0),
                last_first: (0.0, 20.0),
                last_last: (30.0, 22.0),
            },
            4,
            3,
            -15.0,
            1.0,
            0.0,
        )
        .expect("valid");
        // Halfway across the top edge must pick up half the skew, not zero.
        let (x, y) = t.cell(0, 2).expect("in range");
        assert!((x - 20.0).abs() < 1e-9, "x was {x}");
        assert!(
            (y - 4.0 / 3.0).abs() < 1e-9,
            "a squared-off model would put this at y = 0; got {y}"
        );
    }

    #[test]
    fn a_single_column_tray_does_not_divide_by_zero() {
        let t = MatrixTray::new(
            3,
            "SOP",
            "SOP8",
            TrayCorners {
                first_first: (5.0, 5.0),
                first_last: (5.0, 5.0),
                last_first: (5.0, 25.0),
                last_last: (5.0, 25.0),
            },
            1,
            3,
            -15.0,
            1.0,
            0.0,
        )
        .expect("valid");
        assert_eq!(t.cell(0, 0).expect("in range"), (5.0, 5.0));
        assert_eq!(t.cell(2, 0).expect("in range"), (5.0, 25.0));
    }

    #[test]
    fn a_tray_with_no_cells_is_refused_rather_than_built() {
        let corners = square_tray().corners;
        assert_eq!(
            MatrixTray::new(4, "x", "y", corners, 0, 3, 0.0, 0.0, 0.0),
            Err(TrayError::EmptyGrid)
        );
        assert_eq!(
            MatrixTray::new(4, "x", "y", corners, 3, 0, 0.0, 0.0, 0.0),
            Err(TrayError::EmptyGrid)
        );
    }

    #[test]
    fn a_corner_that_is_not_a_number_is_refused() {
        let corners = TrayCorners {
            first_first: (f64::NAN, 0.0),
            first_last: (1.0, 0.0),
            last_first: (0.0, 1.0),
            last_last: (1.0, 1.0),
        };
        assert_eq!(
            MatrixTray::new(5, "x", "y", corners, 2, 2, 0.0, 0.0, 0.0),
            Err(TrayError::NonFiniteCorner)
        );
    }

    #[test]
    fn cells_are_taken_in_row_major_order_and_never_twice() {
        let mut t = square_tray();
        assert_eq!(t.remaining(), 12);
        let (source, _) = t.take_next().expect("first cell");
        assert_eq!(source, PartSource::TrayCell { tray: 1, row: 0, col: 0 });
        let (source, _) = t.take_next().expect("second cell");
        assert_eq!(source, PartSource::TrayCell { tray: 1, row: 0, col: 1 });
        assert_eq!(t.remaining(), 10);
        assert_eq!(t.mark_taken(0, 0), Err(TrayError::CellAlreadyTaken { row: 0, col: 0 }));
    }

    #[test]
    fn a_tray_runs_out_rather_than_wrapping_to_the_start() {
        let mut t = square_tray();
        for _ in 0..12 {
            t.take_next().expect("cell");
        }
        assert_eq!(t.remaining(), 0);
        assert_eq!(t.take_next(), Err(TrayError::TrayExhausted(1)));
    }

    #[test]
    fn an_abnormal_tray_supplies_nothing() {
        let mut t = square_tray();
        t.abnormal = true;
        assert_eq!(t.take_next(), Err(TrayError::TrayAbnormal(1)));
        assert_eq!(t.remaining(), 12, "flagging a tray does not consume it");
    }

    #[test]
    fn a_cell_outside_the_grid_is_refused_by_name() {
        let t = square_tray();
        assert_eq!(t.cell(3, 0), Err(TrayError::CellOutOfRange { row: 3, col: 0 }));
        assert_eq!(t.cell(0, 4), Err(TrayError::CellOutOfRange { row: 0, col: 4 }));
    }

    #[test]
    fn a_bulk_tray_has_no_pick_point_until_vision_finds_one() {
        let mut b = BulkTray::new(1, "0402", "0402", (-50.0, -100.0), (55.0, 50.0));
        // ⚠ Not the plate centre — the centre is where the camera looks.
        assert_eq!(b.pick_point(), None);
        assert!(!b.admits_pick(), "no template and no hit");

        b.template = Some("0402-bulk".to_owned());
        assert!(!b.admits_pick(), "a template without a hit is still nothing to pick");

        b.record_vision_hit(-52.0, -103.0, 17.5).expect("inside the region");
        assert_eq!(b.pick_point(), Some((-52.0, -103.0, 17.5)));
        assert!(b.admits_pick());

        b.consume_located();
        assert_eq!(b.pick_point(), None, "one hit is one part");
    }

    #[test]
    fn a_vision_hit_outside_the_search_region_is_refused() {
        let mut b = BulkTray::new(1, "0402", "0402", (0.0, 0.0), (10.0, 10.0));
        assert_eq!(
            b.record_vision_hit(25.0, 0.0, 0.0),
            Err(TrayError::CellOutOfRange { row: 0, col: 0 })
        );
        assert_eq!(b.pick_point(), None, "a refused hit is not stored");
        assert_eq!(b.record_vision_hit(f64::INFINITY, 0.0, 0.0), Err(TrayError::NonFiniteCorner));
    }

    #[test]
    fn a_tray_switched_out_of_the_job_supplies_nothing_even_with_a_hit() {
        let mut b = BulkTray::new(2, "0402", "0402", (0.0, 0.0), (10.0, 10.0));
        b.template = Some("t".to_owned());
        b.record_vision_hit(1.0, 1.0, 0.0).expect("inside");
        b.do_not_place = true;
        assert!(!b.admits_pick());
    }
}
