#![allow(clippy::indexing_slicing)] // fixtures are known-good; an OOB index is a failing test

//! Integration test over the real (sanitized) parameter files.
//!
//! These fixtures are the machine's actual exported calibration, with two changes and
//! nothing else: the operating-params file has its licence fingerprint replaced with
//! `[REDACTED]`, and files carrying a Windows account path (`dqzb`, `lswj`, `tfwj`) and
//! the licence file (`dsznkj.bf`) are omitted entirely. The coordinate data is
//! untouched — it is the calibration the migration exists to preserve.
//!
//! `gdsj-utf16le.bin` is the real file in its original UTF-16 LE encoding, kept so the
//! encoding detection is exercised against genuine bytes rather than a synthetic sample.

use smt_migration::{encoding, load_dir, vacuum};
use std::path::PathBuf;

fn fixtures() -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures")
}

#[test]
fn the_real_files_load_and_agree_with_the_owners_machine() {
    let files = load_dir(fixtures()).expect("the fixture directory loads");

    // 64 feeder rows in the export (the machine has 80 positions; the rest are unfitted).
    let feeders = files.feeders.expect("fdsj.txt present");
    assert_eq!(feeders.slots.len(), 64);
    let slot1 = &feeders.slots[0];
    assert_eq!(slot1.x_mm, -534.04);
    assert_eq!(slot1.y_mm, -405.19);
    // Column 5 is the pick angle (0); column 6 is the legacy pick depth Z.
    assert_eq!(slot1.pick_angle_deg, 0.0, "column 5 is the angle, uniformly 0");
    assert_eq!(slot1.legacy_pick_z_mm, -15.0, "column 6 is the legacy pick depth");

    // 12 head rows, of which 7 are fitted.
    let nozzles = files.nozzles.expect("xzsj.txt present");
    assert_eq!(nozzles.heads.len(), 12);
    assert_eq!(nozzles.fitted().count(), 7);

    // The panel is a 10x10 array of 100 X/Y positions — NOT a height grid.
    let panel = files.panel.expect("pbsj.txt present");
    assert_eq!(panel.positions.len(), 100);
    let ((min_x, _), (max_x, _)) = panel.bounds().expect("non-empty");
    assert_eq!(min_x, -62.37);
    assert_eq!(max_x, 10.00);

    // The package library's column 2 is a nozzle number; the real library uses these.
    let packages = files.packages.expect("fzku.txt present");
    assert_eq!(packages.referenced_nozzles(), vec![501, 503, 505, 507]);

    // Camera optical centre matches the reverse-engineering report exactly.
    let camera = files.camera.expect("xjsj.txt present");
    assert_eq!(camera.center_x_mm, -295.04);
    assert_eq!(camera.center_y_mm, -315.55);

    // Vacuum threshold.
    assert_eq!(files.vacuum.expect("gdsj.txt present").seated_threshold_adc, 156);

    // Axis limits recovered from operating params, and the licence fingerprint redacted.
    let machine = files.machine.expect("machine-params.txt present");
    let limits = machine.axis_limits.clone().expect("limit line found");
    assert_eq!(limits.x_limit_mm, -660.0);
    assert_eq!(limits.y_limit_mm, -430.0);
    // The redacted marker means the licence hash is not in the parsed result. (The
    // fixture pre-redacts it, so no Redaction is *detected* — the point is the hash is
    // absent from everything the loader returns.)
    assert!(!format!("{machine:?}").contains("A1B2C3D4"));
}

#[test]
fn the_real_utf16le_file_is_decoded_correctly_from_raw_bytes() {
    let bytes = std::fs::read(fixtures().join("gdsj-utf16le.bin")).expect("reads");
    // Confirm it really is UTF-16 (odd bytes would be a wrong fixture).
    let decoded = encoding::decode(&bytes).expect("decodes");
    assert!(matches!(
        decoded.encoding,
        encoding::DetectedEncoding::Utf16LeBom | encoding::DetectedEncoding::Utf16LeSniffed
    ));
    let v = vacuum::parse(&decoded.text).expect("parses");
    assert_eq!(v.seated_threshold_adc, 156, "the real UTF-16 file yields the right number");
}
