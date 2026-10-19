//! `fdsj.txt` — feeder coordinate data (`飞达坐标数据`).
//!
//! Ground truth from the real file, which corrects the reverse-engineering report:
//! there are **80 feeder positions** on this machine (the report said 12), arranged in
//! two banks — a front bank at Y ≈ -405 and a rear bank at Y ≈ +60. Each row, with the
//! column names the vendor's own feeder grid gives them (`docs/VENDOR-APP-FEATURES.md`
//! §2.3):
//!
//! ```text
//! 10,C0201/0.1uf,C0201,-436.15,-402.73,0,-25,50,False,False,运行,打开,校正,模板,4,
//! │  │           │     │       │       │ │   │  │     │     │                   └ 14 飞达规格 (pitch)
//! │  │           │     │       │       │ │   │  │     │     └ 10-13 the grid's button captions
//! │  │           │     │       │       │ │   │  │     └ 9 缺料 out of material
//! │  │           │     │       │       │ │   │  └ 8 连打 continuous fire
//! │  │           │     │       │       │ │   └ 7 间隔时间 interval, ms
//! │  │           │     │       │       │ └ 6 取料高度 pick height, old Z frame
//! │  │           │     │       │       └ 5 角度补偿 angle compensation, degrees
//! │  │           │     │       └ 4 Y, legacy frame
//! │  │           │     └ 3 X, legacy frame
//! │  │           └ 2 package
//! │  └ 1 part name
//! └ 0 slot index, 1-based
//! ```
//!
//! Columns 5, 6, 7 and 14 used to be read as a Z offset, a pick angle, a tape pitch and a
//! group, names taken from the reverse-engineering report and the look of the values. The
//! grid's headers overturn all four: the uniformly-zero column 5 is the angle
//! compensation, the negative numbers beside it (`-15`, `-25`, `-27`) are the pick
//! **height**, the `50` is the interval the vendor sleeps between the frames of a feeder
//! advance (`docs/udp-protocol.md` §10.21), and column 14 is the feeder pitch. Under the
//! old names a consumer that turned the nozzle to the "pick angle" turned it by a Z
//! height. The fields now carry the grid's names, so nothing can do that by reading a
//! field name.
//!
//! ## ⚠ What these numbers are not
//!
//! Every coordinate here is in the **legacy negative frame** the vendor software drove:
//! 100 pulses/mm, with its travel limits at X `-660` / Y `-430` ([`crate::machine`]).
//! The frame this host commands has its own origin, sign and scale, and no conversion
//! between the two has been measured. A migrated X/Y is never to be used unconverted: it
//! is evidence for teaching a feeder, not a place to send the gantry. The pick height is
//! in the old Z frame and is **never a live depth**: this host's Z zero, direction and
//! scale are its own, and a nozzle sent to `-25` in this host's frame goes to a depth
//! nobody has measured.
//!
//! Nothing in this module is a safety function: naming these columns rightly removes one
//! way to misuse them and adds no protection. The standing residuals are unchanged: a
//! single-channel E-stop that needs a person; no external device monitoring; no guard
//! interlock; no controller- or drive-enforced travel limit (the soft limits live only in
//! the host); racking (Y1 against Y2) undetected; the vendor boards acknowledge nothing,
//! so a Z height is a belief; no software stop is proven to reach the head board's Z
//! lifts.

use crate::record::{FieldError, Fields};
use crate::section::SectionedFile;

/// One feeder slot's tuned configuration.
///
/// ⚠ X, Y and the pick height are in the vendor's frames, not this host's (see the module
/// documentation). An empty numeric cell is `None`, never a number nobody wrote.
#[derive(Debug, Clone, PartialEq)]
pub struct FeederSlot {
    /// 1-based slot index as written in the file.
    pub index: i64,
    /// Part name, if the slot is assigned one (e.g. `"C0201/0.1uf"`).
    pub name: Option<String>,
    /// Package, if named (e.g. `"C0201"`).
    pub package: Option<String>,
    /// Pick X, millimetres in the legacy negative frame (100 pulses/mm). Never to be
    /// used unconverted.
    pub x_mm: f64,
    /// Pick Y, millimetres in the legacy negative frame (100 pulses/mm). Never to be
    /// used unconverted.
    pub y_mm: f64,
    /// Column 5, 角度补偿: the lane's angle compensation, degrees, signed. `0` on every
    /// lane of the real export. Which way a positive value turns the nozzle on this
    /// machine is unmeasured (`smt_contract::migration`'s `fdsj.txt:slot.pick_angle`
    /// gap).
    pub angle_comp_deg: Option<f64>,
    /// Column 6, 取料高度: the height the vendor software picked at, millimetres in its
    /// own Z frame (`-15`, `-16`, `-25` and `-27` in the real export). ⚠ Never a live
    /// depth: no conversion from the old Z frame to this host's has been measured.
    pub pick_height_legacy_mm: Option<f64>,
    /// Column 7, 间隔时间: milliseconds the vendor sleeps between the `01<n>k` /
    /// `01<n>q` frames of this lane's advance (`docs/udp-protocol.md` §10.21-§10.22).
    /// `50` on all but one lane of the real export.
    pub interval_ms: Option<f64>,
    /// Column 14, 飞达规格: the feeder pitch, millimetres (`4`, `12` and `16` occur; most
    /// rows of the real export leave it empty). Carried verbatim; nothing uses it yet.
    pub feeder_pitch_mm: Option<i64>,
}

/// Feeder data plus anything the parser could not place.
#[derive(Debug, Clone, PartialEq)]
pub struct FeederFile {
    /// Every parsed slot, in file order.
    pub slots: Vec<FeederSlot>,
    /// The `===***其他数据***===` (other data) trailer values, kept verbatim. In the
    /// real file this is `110,100`; its meaning is undocumented, so it is not
    /// interpreted, only preserved.
    pub other_data: Vec<String>,
}

/// Parse `fdsj.txt` from already-decoded text.
///
/// # Errors
/// [`FieldError`] naming the offending line if a coordinate column is malformed. Rows
/// whose numeric columns are simply empty (an unconfigured slot) are skipped, not
/// errored — an empty slot is normal.
pub fn parse(text: &str) -> Result<FeederFile, FieldError> {
    let file = SectionedFile::parse(text);
    let mut slots = Vec::new();
    let mut other_data = Vec::new();

    for section in file.sections() {
        let is_other = section.header.map(|h| h.contains("其他")).unwrap_or(false);
        for (line, record) in section.rows() {
            let f = Fields::split(*line, record);
            if is_other {
                other_data.push((*record).to_owned());
                continue;
            }
            // A row with no X coordinate is an empty slot line; skip it rather than
            // failing the whole file.
            let Some(x_mm) = f.f64_opt(3)? else {
                continue;
            };
            slots.push(FeederSlot {
                index: f.i64(0)?,
                name: f.text_opt(1).map(str::to_owned),
                package: f.text_opt(2).map(str::to_owned),
                x_mm,
                y_mm: f.f64(4)?,
                angle_comp_deg: f.f64_opt(5)?,
                pick_height_legacy_mm: f.f64_opt(6)?,
                interval_ms: f.f64_opt(7)?,
                feeder_pitch_mm: f.i64_opt(14)?,
            });
        }
    }
    Ok(FeederFile { slots, other_data })
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = "===***飞达坐标数据***===\r\n\
        1,,,-534.04,-405.19,0,-15,50,False,False,运行,打开,校正,模板,12,\r\n\
        10,C0201/0.1uf,C0201,-436.15,-402.73,0,-25,50,False,False,运行,打开,校正,模板,4,\r\n\
        65,,,,,,,,,,运行,打开,校正,模板,,\r\n\
        ===***其他数据***===\r\n\
        110,100\r\n";

    #[test]
    fn parses_named_and_unnamed_slots() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.slots.len(), 2, "the empty slot 65 is skipped");
        let s1 = &f.slots[0];
        assert_eq!(s1.index, 1);
        assert_eq!(s1.name, None);
        assert_eq!(s1.x_mm, -534.04);
        assert_eq!(s1.feeder_pitch_mm, Some(12));

        let s10 = &f.slots[1];
        assert_eq!(s10.name.as_deref(), Some("C0201/0.1uf"));
        assert_eq!(s10.package.as_deref(), Some("C0201"));
        assert_eq!(s10.pick_height_legacy_mm, Some(-25.0));
        assert_eq!(s10.feeder_pitch_mm, Some(4));
    }

    #[test]
    fn columns_five_to_seven_carry_the_vendor_grids_names() {
        // Row 1 of the real fdsj.txt: `1,,,-534.04,-405.19,0,-15,50`. The -15 is the
        // 取料高度 pick height; it used to be read as the pick angle, so a consumer turned
        // the nozzle by a Z height.
        let f = parse(SAMPLE).expect("parses");
        let s1 = &f.slots[0];
        assert_eq!(s1.angle_comp_deg, Some(0.0), "column 5 is 角度补偿");
        assert_eq!(s1.pick_height_legacy_mm, Some(-15.0), "column 6 is 取料高度");
        assert_eq!(s1.interval_ms, Some(50.0), "column 7 is 间隔时间");
    }

    #[test]
    fn a_non_zero_compensation_stays_apart_from_the_height() {
        let text = "===***飞达坐标数据***===\r\n\
            3,,,-499.70,-405.38,2.5,-27,100,False,False,运行,打开,校正,模板,16,\r\n";
        let s = &parse(text).expect("parses").slots[0];
        assert_eq!(s.angle_comp_deg, Some(2.5));
        assert_eq!(s.pick_height_legacy_mm, Some(-27.0));
        assert_eq!(s.interval_ms, Some(100.0));
        assert_eq!(s.feeder_pitch_mm, Some(16));
    }

    #[test]
    fn an_empty_cell_is_none_never_zero() {
        // A positioned lane whose other numeric cells are blank: no compensation, height,
        // interval or pitch is invented for it.
        let text = "===***飞达坐标数据***===\r\n\
            2,,,-517.03,-405.16,,,,False,False,运行,打开,校正,模板,,\r\n";
        let s = &parse(text).expect("parses").slots[0];
        assert_eq!(s.x_mm, -517.03);
        assert_eq!(s.angle_comp_deg, None);
        assert_eq!(s.pick_height_legacy_mm, None);
        assert_eq!(s.interval_ms, None);
        assert_eq!(s.feeder_pitch_mm, None);
    }

    #[test]
    fn the_other_data_trailer_is_preserved_not_interpreted() {
        let f = parse(SAMPLE).expect("parses");
        assert_eq!(f.other_data, vec!["110,100".to_string()]);
    }
}
