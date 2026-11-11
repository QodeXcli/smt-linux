//! The console's reading of `head-backend.json` over the shared table of sample files
//! (re-review of the second fix chain, group rust, item 7).
//!
//! `scripts/fixtures/head_backend_samples.json` is read by three other tests (the server's
//! `Resolve-HeadBackend`, `camera_service.py` and `test-leds.ps1`), each of which compares
//! its own reader with the row's `vendor` flag. The Rust console (`smt_link::head_backend`)
//! is the fourth parser of the file and was not one of them: it disagreed with the table on
//! one row (a lone surrogate `\u` escape, which `serde_json` refuses and the server
//! accepts) and has a second difference that the table does not hold (nesting of 128 levels
//! or more). This test makes it a reader of the table for the direction that matters to a
//! stop, and pins the two places where it is deliberately stricter, by name.
//!
//! **What it asserts.** A row marked `vendor: true` is a file the server resolves to
//! `vendor-udp`: the vendor head board is the head, so the console must not read it as a
//! PLC (that would drop the head `106r`). Every such row must read `VendorUdp`, except the
//! rows named in [`STRICTER_THAN_THE_SERVER`], which read `Unreadable` (which sends the head
//! frame, the safe direction) and whose reason does not call the file "not valid JSON".
//! The rows are written as files in a scratch directory and read through
//! `read_head_backend`, so the byte decoding, the size cap and the parse are all in the
//! path. Positive controls (real PLC documents, in several encodings, must read `Plc`) keep
//! the "never Plc" assertion from being satisfied by a reader that never says Plc.
//!
//! **What it does not assert.** What the console does with a row marked `vendor: false`:
//! it is looser than the server there (it reads `head.backend` and nothing else), which is
//! recorded in `docs/HEAD-BACKEND.md` section 1.3 and is not a defect of this test. The
//! table is not edited by this test, and Windows PowerShell 5.1 is not run.
//!
//! It reads files in a scratch directory under the system temp directory and sends nothing
//! to any address. ⚠ The E-stop is single-channel, has no external device monitoring and no
//! guard interlock, and needs a person; a green run here measures nothing about a board and
//! is not a safety function.

use smt_link::head_backend::{read_head_backend, HeadBackendReading};
use smt_link::soft_stop::run_soft_stop;
use smt_link::udp::{encode_soft_stop_all, ControllerId};
use std::fs;
use std::path::PathBuf;

const TABLE: &str = include_str!("../../scripts/fixtures/head_backend_samples.json");

/// The rows marked `vendor: true` that the console reads as `Unreadable` on purpose, by the
/// row's name, with the words its reason must contain. Each is a file the server (pwsh
/// 7.4.14) resolves to `vendor-udp`. The report calls the first "row 16" (counting from 0).
const STRICTER_THAN_THE_SERVER: [(&str, &str); 1] =
    [("a lone surrogate escape in a string", "half of a surrogate pair")];

/// Rows that are real PLC documents (the server resolves them to a PLC mode), by name: the
/// console must read each as `Plc`.
const PLC_ROWS: [&str; 6] =
    ["plc-sim", "plc-bench", "plc-t13", "plc-machine", "UTF-16 LE plc-sim", "UTF-32 BE plc-bench"];

struct Sample {
    name: String,
    vendor: bool,
    bytes: Vec<u8>,
}

fn hex_bytes(hex: &str) -> Vec<u8> {
    let digits: Vec<u8> = hex.bytes().collect();
    digits
        .chunks(2)
        .map(|pair| {
            let text = std::str::from_utf8(pair).expect("hex digits are ASCII");
            u8::from_str_radix(text, 16).expect("a hex byte")
        })
        .collect()
}

fn samples() -> Vec<Sample> {
    let table: serde_json::Value = serde_json::from_str(TABLE).expect("the table is JSON");
    assert_eq!(table.get("schema").and_then(serde_json::Value::as_i64), Some(1), "the schema");
    table
        .get("samples")
        .and_then(serde_json::Value::as_array)
        .expect("the table has a list of samples")
        .iter()
        .map(|row| {
            let str_of = |key: &str| row.get(key).and_then(serde_json::Value::as_str);
            let name = str_of("name").expect("a name").to_owned();
            let vendor =
                row.get("vendor").and_then(serde_json::Value::as_bool).expect("a vendor flag");
            let bytes = match (str_of("text"), str_of("hex")) {
                (Some(text), None) => text.as_bytes().to_vec(),
                (None, Some(hex)) => hex_bytes(hex),
                other => panic!("{name}: a row has text or hex, not {other:?}"),
            };
            Sample { name, vendor, bytes }
        })
        .collect()
}

struct Scratch(PathBuf);
impl Scratch {
    fn new(tag: &str) -> Self {
        let dir =
            std::env::temp_dir().join(format!("smt-link-hb-samples-{}-{tag}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        Scratch(dir)
    }
    /// The reading of a file holding `bytes`.
    fn read(&self, file_name: &str, bytes: &[u8]) -> HeadBackendReading {
        let p = self.0.join(file_name);
        fs::write(&p, bytes).unwrap();
        read_head_backend(std::slice::from_ref(&p))
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn the_table_is_not_thin() {
    // The same lower bounds as the other readers of the table keep: a truncated table must
    // not turn the assertions below into nothing.
    let rows = samples();
    let vendor = rows.iter().filter(|r| r.vendor).count();
    assert!(rows.len() >= 100, "{} rows", rows.len());
    assert!(vendor >= 20, "{vendor} vendor rows");
    assert!(rows.len() - vendor >= 60, "{} other rows", rows.len() - vendor);
}

#[test]
fn a_file_the_server_resolves_to_vendor_udp_never_reads_as_a_plc_in_the_console() {
    let d = Scratch::new("vendor");
    let rows = samples();
    let mut stricter: Vec<String> = Vec::new();
    for (i, row) in rows.iter().enumerate().filter(|(_, r)| r.vendor) {
        let reading = d.read(&format!("row-{i}.json"), &row.bytes);
        // ⚠ The direction: a vendor machine's head frame is never dropped on one of these.
        assert!(
            !reading.head_is_not_the_vendor_board(),
            "row {i} {:?} is a vendor-udp file and reads as a PLC: {reading:?}",
            row.name
        );
        if let Some((_, words)) =
            STRICTER_THAN_THE_SERVER.iter().find(|(name, _)| *name == row.name)
        {
            match &reading {
                HeadBackendReading::Unreadable { why, .. } => {
                    assert!(why.contains(words), "{:?}: {why}", row.name);
                    assert!(!why.contains("not valid JSON"), "{:?}: {why}", row.name);
                }
                other => panic!("{:?} is pinned as Unreadable, got {other:?}", row.name),
            }
            stricter.push(row.name.clone());
        } else {
            assert!(
                matches!(reading, HeadBackendReading::VendorUdp { .. }),
                "row {i} {:?} is a vendor-udp file that the console does not read as \
                 vendor-udp: {reading:?}. If the console is meant to be stricter here, name \
                 the row in STRICTER_THAN_THE_SERVER and record it in docs/HEAD-BACKEND.md.",
                row.name
            );
        }
    }
    // Every pinned name is in the table exactly once and was met: a renamed row fails here and
    // does not quietly unpin the exception.
    for (name, _) in STRICTER_THAN_THE_SERVER {
        assert_eq!(rows.iter().filter(|r| r.name == name).count(), 1, "{name:?} in the table");
        assert!(stricter.iter().any(|n| n == name), "{name:?} is a vendor row that was read");
    }
    assert_eq!(stricter.len(), STRICTER_THAN_THE_SERVER.len());
}

#[test]
fn the_plc_documents_of_the_table_read_as_a_plc_so_the_check_above_can_fail() {
    // Positive controls: a reader that never said Plc would pass the check above. Each of
    // these is a real PLC document, in the encodings the server honours, and the console
    // must read it as one (the combined review's item r1-14).
    let d = Scratch::new("plc");
    let rows = samples();
    for name in PLC_ROWS {
        let matching: Vec<(usize, &Sample)> =
            rows.iter().enumerate().filter(|(_, r)| r.name == name).collect();
        assert_eq!(matching.len(), 1, "{name:?} in the table");
        for (i, row) in matching {
            assert!(!row.vendor, "{name:?} is not a vendor row");
            let reading = d.read(&format!("plc-{i}.json"), &row.bytes);
            assert!(
                matches!(reading, HeadBackendReading::Plc { .. }),
                "{name:?} should read as a PLC: {reading:?}"
            );
        }
    }
}

/// A document that names `backend`, whose `link` is nested `levels - 1` arrays deep, so that
/// the whole document is `levels` deep counting the top-level object as level 1.
fn nested_document(backend: &str, levels: usize) -> Vec<u8> {
    let arrays = levels - 1;
    format!(
        r#"{{"schema":1,"head":{{"backend":"{backend}"}},"link":{}{}}}"#,
        "[".repeat(arrays),
        "]".repeat(arrays)
    )
    .into_bytes()
}

#[test]
fn nesting_the_table_does_not_hold_is_read_to_127_levels_and_refused_from_128() {
    // The second place where the console is stricter. The table has no depth rows (the
    // other readers' parsers differ on them and Windows PowerShell 5.1 was not run), so they
    // are built here. Under pwsh 7.4.14 the server reads these to at least 1001 levels.
    let d = Scratch::new("depth");
    for (backend, vendor) in [("vendor-udp", true), ("plc-sim", false)] {
        let at = d.read(&format!("{backend}-127.json"), &nested_document(backend, 127));
        if vendor {
            assert!(matches!(at, HeadBackendReading::VendorUdp { .. }), "{backend}: {at:?}");
        } else {
            assert!(matches!(at, HeadBackendReading::Plc { .. }), "{backend}: {at:?}");
        }
        for levels in [128, 129, 500] {
            let over =
                d.read(&format!("{backend}-{levels}.json"), &nested_document(backend, levels));
            match &over {
                HeadBackendReading::Unreadable { why, .. } => {
                    assert!(
                        why.contains("nests 128 levels deep or more"),
                        "{backend} {levels}: {why}"
                    );
                    assert!(!why.contains("not valid JSON"), "{backend} {levels}: {why}");
                }
                other => panic!("{backend} at {levels} levels: expected Unreadable, got {other:?}"),
            }
            // ⚠ The direction: too deep to read is not a PLC reading, so the head frame goes.
            assert!(!over.head_is_not_the_vendor_board(), "{backend} {levels}");
        }
    }
}

#[test]
fn a_plc_document_the_console_refuses_to_parse_still_sends_the_head_frame_and_the_note_is_true() {
    // Item 7's scenario end to end: a plc-sim document with a lone surrogate escape (or
    // 128 levels) in its link block. The server resolves plc-sim; the console cannot read
    // it, sends the head 106r (the safe direction) and must not tell the operator that the
    // file is not valid JSON.
    let d = Scratch::new("note");
    let surrogate: &[u8] = br#"{"schema":1,"head":{"backend":"plc-sim"},"link":{"x":"\ud800"}}"#;
    for (what, bytes, words) in [
        ("lone surrogate", surrogate.to_vec(), "half of a surrogate pair"),
        ("128 levels", nested_document("plc-sim", 128), "nests 128 levels deep or more"),
    ] {
        let reading = d.read("plc-doc.json", &bytes);
        let mut sent: Vec<(ControllerId, String)> = Vec::new();
        let report = run_soft_stop(
            &encode_soft_stop_all(),
            || reading.clone(),
            |c, b| {
                sent.push((c, String::from_utf8(b.to_vec()).unwrap()));
                Ok::<(), String>(())
            },
        );
        assert_eq!(sent.len(), 4, "{what}: all four frames go");
        assert_eq!(sent.last(), Some(&(ControllerId::Head, "106r".to_owned())), "{what}");
        assert!(report.every_step_sent(), "{what}");
        assert!(report.text.contains("NOTE:"), "{what}: {}", report.text);
        assert!(report.text.contains(words), "{what}: {}", report.text);
        assert!(!report.text.contains("not valid JSON"), "{what}: {}", report.text);
    }
}
