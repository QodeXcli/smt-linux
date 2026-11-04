//! Which head this machine has, as `head-backend.json` says it (head-backend step S15).
//!
//! The server resolves a head backend from `head-backend.json` (`docs/HEAD-BACKEND.md`
//! section 1): the vendor head board (`vendor-udp`, the default) or the head PLC
//! (`plc-sim`, `plc-bench`, `plc-t13`, `plc-machine`). The Rust console talks to the
//! vendor head board directly, so under a PLC backend one of its datagrams, the head half
//! of the soft stop, goes to an address that is no longer the head. This module reads the
//! file so that the console can see that. It sends nothing and changes nothing.
//!
//! It looks at `head.backend` and nothing else. The server's resolver also checks the
//! schema number, the set of top-level keys and the gate; the console does not repeat
//! them (a file that names a PLC backend and that the server refuses sends the server no
//! head frame either, so refusing the vendor head frame agrees with it).
//!
//! # ⚠ A host check on a file, not a safety function
//!
//! A file edited after the console started is seen only by the next stop, a file in a
//! place this module does not look is not seen at all, and a PLC backend chosen by other
//! means is not seen. The E-stop is single-channel, has no external device monitoring
//! and no guard interlock, and needs a person; nothing here changes that.

use std::io::ErrorKind;
use std::path::{Path, PathBuf};

/// The environment variable that names the file, as for `camera_service.py` and
/// `test-leds.ps1`.
pub const BACKEND_FILE_ENV: &str = "SMT_HEAD_BACKEND_FILE";

/// The file's name when the variable is not set.
pub const BACKEND_FILE_NAME: &str = "head-backend.json";

/// The name a file gives its head, when it gives one this module understands.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NamedBackend {
    /// `vendor-udp`: the vendor head board.
    VendorUdp,
    /// A name that begins `plc-`: the head PLC, in the mode the name says.
    Plc(String),
}

/// What the console could learn about the head backend.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HeadBackendReading {
    /// No file at any place looked: the vendor head board, as before this step.
    NoFile,
    /// A file that says `vendor-udp`.
    VendorUdp {
        /// The file.
        file: PathBuf,
    },
    /// A file whose `head.backend` begins `plc-`: the head is the PLC, not the vendor board.
    Plc {
        /// The file.
        file: PathBuf,
        /// The name it gives (`plc-sim`, `plc-bench`, ...).
        backend: String,
    },
    /// A file is present and the console cannot tell what it says.
    Unreadable {
        /// The file.
        file: PathBuf,
        /// Why not, in words.
        why: String,
    },
}

impl HeadBackendReading {
    /// Does this reading say the head is not the vendor head board? Only a positive
    /// reading of a PLC backend does. ⚠ An unreadable file does not: a stop is not
    /// dropped on a file the console cannot understand (see `soft_stop`).
    #[must_use]
    pub const fn head_is_not_the_vendor_board(&self) -> bool {
        matches!(self, HeadBackendReading::Plc { .. })
    }

    /// How firmly a reading says the head is not the vendor board, for choosing between
    /// the files found in several places: a PLC file beats an unreadable one, which beats
    /// a vendor one, which beats none.
    const fn rank(&self) -> u8 {
        match self {
            HeadBackendReading::Plc { .. } => 3,
            HeadBackendReading::Unreadable { .. } => 2,
            HeadBackendReading::VendorUdp { .. } => 1,
            HeadBackendReading::NoFile => 0,
        }
    }
}

/// Read what a file's text says about the head. Pure.
///
/// # Errors
/// The reason, in words, when the text does not name a backend this module understands:
/// not JSON, not an object, no `head` object, no `head.backend` string, or a name that is
/// neither `vendor-udp` nor begins `plc-`. The name test is exact and case-sensitive, as
/// the resolver's and `test-leds.ps1`'s are.
pub fn classify_head_backend_text(text: &str) -> Result<NamedBackend, String> {
    let text = text.strip_prefix('\u{feff}').unwrap_or(text);
    let doc: serde_json::Value =
        serde_json::from_str(text).map_err(|e| format!("it is not valid JSON ({e})"))?;
    let obj = doc.as_object().ok_or_else(|| "it is not one JSON object".to_owned())?;
    let head = obj
        .get("head")
        .and_then(serde_json::Value::as_object)
        .ok_or_else(|| "it has no \"head\" object".to_owned())?;
    let name = head
        .get("backend")
        .and_then(serde_json::Value::as_str)
        .ok_or_else(|| "head.backend is missing or is not a string".to_owned())?;
    if name == "vendor-udp" {
        Ok(NamedBackend::VendorUdp)
    } else if name.starts_with("plc-") {
        Ok(NamedBackend::Plc(name.to_owned()))
    } else {
        Err(format!("head.backend is {name:?}, which is neither vendor-udp nor a plc- name"))
    }
}

/// The places to look, in order. Pure.
///
/// With the environment variable set and not empty, that path alone. Without it the
/// console has no "beside the script", so it looks in the directory it was started from
/// and in the workspace root it was built in, which is where the server reads the file.
#[must_use]
pub fn head_backend_candidates(
    env_value: Option<&str>,
    start_dir: Option<&Path>,
    workspace_root: Option<&Path>,
) -> Vec<PathBuf> {
    if let Some(v) = env_value.filter(|v| !v.is_empty()) {
        return vec![PathBuf::from(v)];
    }
    let mut out: Vec<PathBuf> = Vec::new();
    for dir in [start_dir, workspace_root].into_iter().flatten() {
        let p = dir.join(BACKEND_FILE_NAME);
        if !out.contains(&p) {
            out.push(p);
        }
    }
    out
}

/// Read the files at `candidates` and say what the head is. Reads files; sends nothing.
///
/// A path with no file is skipped. A path that cannot be read, or whose text is not
/// understood, is `Unreadable`. If several files are found the firmest answer wins: a
/// PLC file over an unreadable one over a vendor one.
#[must_use]
pub fn read_head_backend(candidates: &[PathBuf]) -> HeadBackendReading {
    let mut best = HeadBackendReading::NoFile;
    for file in candidates {
        let found = match std::fs::read(file) {
            Err(e) if e.kind() == ErrorKind::NotFound => continue,
            Err(e) => HeadBackendReading::Unreadable {
                file: file.clone(),
                why: format!("it could not be read ({e})"),
            },
            Ok(bytes) => match String::from_utf8(bytes) {
                Err(_) => HeadBackendReading::Unreadable {
                    file: file.clone(),
                    why: "it is not valid UTF-8".to_owned(),
                },
                Ok(text) => match classify_head_backend_text(&text) {
                    Ok(NamedBackend::VendorUdp) => {
                        HeadBackendReading::VendorUdp { file: file.clone() }
                    }
                    Ok(NamedBackend::Plc(backend)) => {
                        HeadBackendReading::Plc { file: file.clone(), backend }
                    }
                    Err(why) => HeadBackendReading::Unreadable { file: file.clone(), why },
                },
            },
        };
        if found.rank() > best.rank() {
            best = found;
        }
    }
    best
}

/// The reading for this process: the environment variable, the directory it was started
/// from, and the workspace root it was built in. Reads files; sends nothing.
#[must_use]
pub fn read_head_backend_here() -> HeadBackendReading {
    let env_value = std::env::var(BACKEND_FILE_ENV).ok();
    let start_dir = std::env::current_dir().ok();
    let workspace_root = Path::new(env!("CARGO_MANIFEST_DIR")).parent();
    let candidates =
        head_backend_candidates(env_value.as_deref(), start_dir.as_deref(), workspace_root);
    read_head_backend(&candidates)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn text(backend: &str) -> String {
        format!(r#"{{"schema":1,"head":{{"backend":"{backend}"}},"plc":{{}},"link":{{}}}}"#)
    }

    /// A scratch directory under the system temp dir, removed on drop.
    struct Scratch(PathBuf);
    impl Scratch {
        fn new(tag: &str) -> Self {
            let dir = std::env::temp_dir()
                .join(format!("smt-link-head-backend-{}-{tag}", std::process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Scratch(dir)
        }
        fn file(&self, name: &str, body: &[u8]) -> PathBuf {
            let p = self.0.join(name);
            fs::write(&p, body).unwrap();
            p
        }
    }
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn vendor_udp_is_vendor_and_every_plc_name_is_plc() {
        assert_eq!(classify_head_backend_text(&text("vendor-udp")), Ok(NamedBackend::VendorUdp));
        for name in ["plc-sim", "plc-bench", "plc-t13", "plc-machine"] {
            assert_eq!(
                classify_head_backend_text(&text(name)),
                Ok(NamedBackend::Plc(name.to_owned())),
                "{name}"
            );
        }
    }

    #[test]
    fn a_byte_order_mark_is_skipped() {
        let with_bom = format!("\u{feff}{}", text("plc-sim"));
        assert_eq!(
            classify_head_backend_text(&with_bom),
            Ok(NamedBackend::Plc("plc-sim".to_owned()))
        );
    }

    #[test]
    fn only_head_backend_is_read() {
        // The server would refuse this file (unknown key, no schema); the console still
        // reads the name, because the server then sends no head frame either.
        let t = r#"{"head":{"backend":"plc-bench"},"surprise":true}"#;
        assert_eq!(classify_head_backend_text(t), Ok(NamedBackend::Plc("plc-bench".to_owned())));
    }

    #[test]
    fn what_cannot_be_understood_is_an_error_with_a_reason() {
        let cases: [(&str, &str); 8] = [
            ("", "not valid JSON"),
            ("{not json", "not valid JSON"),
            ("[]", "not one JSON object"),
            ("{}", "no \"head\" object"),
            (r#"{"head":"vendor-udp"}"#, "no \"head\" object"),
            (r#"{"head":{}}"#, "missing or is not a string"),
            (r#"{"head":{"backend":3}}"#, "missing or is not a string"),
            (r#"{"head":{"backend":"foo"}}"#, "neither vendor-udp nor a plc- name"),
        ];
        for (t, want) in cases {
            let e = classify_head_backend_text(t).unwrap_err();
            assert!(e.contains(want), "{t:?} gave {e:?}, wanted {want:?}");
        }
    }

    #[test]
    fn the_name_test_is_exact_and_case_sensitive() {
        // Like the resolver's -ceq and test-leds.ps1's ordinal StartsWith: a name that is
        // not exactly right is a file the console cannot understand, not a PLC.
        for name in
            ["PLC-SIM", "Plc-sim", "plc", "plc_sim", "vendor-UDP", " plc-sim", "vendor-udp "]
        {
            assert!(classify_head_backend_text(&text(name)).is_err(), "{name:?}");
        }
    }

    #[test]
    fn the_environment_variable_names_the_one_file() {
        let c = head_backend_candidates(
            Some("/etc/x/hb.json"),
            Some(Path::new("/start")),
            Some(Path::new("/root")),
        );
        assert_eq!(c, vec![PathBuf::from("/etc/x/hb.json")]);
    }

    #[test]
    fn without_the_variable_the_start_directory_and_the_workspace_root_are_looked_in() {
        let c = head_backend_candidates(None, Some(Path::new("/start")), Some(Path::new("/root")));
        assert_eq!(
            c,
            vec![
                Path::new("/start").join(BACKEND_FILE_NAME),
                Path::new("/root").join(BACKEND_FILE_NAME)
            ]
        );
        // An empty variable counts as not set, as in camera_service.py.
        assert_eq!(
            head_backend_candidates(Some(""), Some(Path::new("/start")), None),
            vec![Path::new("/start").join(BACKEND_FILE_NAME)]
        );
        // The same place twice is looked in once.
        let same = head_backend_candidates(None, Some(Path::new("/r")), Some(Path::new("/r")));
        assert_eq!(same.len(), 1);
        assert!(head_backend_candidates(None, None, None).is_empty());
    }

    #[test]
    fn no_file_anywhere_is_no_file() {
        let d = Scratch::new("nofile");
        let r = read_head_backend(&[d.0.join("absent-1.json"), d.0.join("absent-2.json")]);
        assert_eq!(r, HeadBackendReading::NoFile);
        assert!(!r.head_is_not_the_vendor_board());
        assert_eq!(read_head_backend(&[]), HeadBackendReading::NoFile);
    }

    #[test]
    fn a_vendor_file_is_vendor_and_a_plc_file_is_plc() {
        let d = Scratch::new("kinds");
        let v = d.file("v.json", text("vendor-udp").as_bytes());
        let p = d.file("p.json", text("plc-sim").as_bytes());
        let rv = read_head_backend(std::slice::from_ref(&v));
        assert_eq!(rv, HeadBackendReading::VendorUdp { file: v });
        assert!(!rv.head_is_not_the_vendor_board());
        let rp = read_head_backend(std::slice::from_ref(&p));
        assert_eq!(rp, HeadBackendReading::Plc { file: p, backend: "plc-sim".to_owned() });
        assert!(rp.head_is_not_the_vendor_board());
    }

    #[test]
    fn a_plc_file_wins_over_a_vendor_file_in_either_order() {
        let d = Scratch::new("both");
        let v = d.file("v.json", text("vendor-udp").as_bytes());
        let p = d.file("p.json", text("plc-bench").as_bytes());
        for order in [[v.clone(), p.clone()], [p.clone(), v.clone()]] {
            let r = read_head_backend(&order);
            assert!(r.head_is_not_the_vendor_board(), "{order:?} gave {r:?}");
        }
    }

    #[test]
    fn a_file_that_cannot_be_understood_is_unreadable_and_is_not_plc() {
        let d = Scratch::new("bad");
        let junk = d.file("junk.json", b"{ nope");
        let bin = d.file("bin.json", &[0xff, 0xfe, 0x00, 0x9f]);
        for f in [junk, bin] {
            let r = read_head_backend(std::slice::from_ref(&f));
            match &r {
                HeadBackendReading::Unreadable { file, why } => {
                    assert_eq!(file, &f);
                    assert!(!why.is_empty());
                }
                other => panic!("expected Unreadable, got {other:?}"),
            }
            // ⚠ Unreadable does not read as "the head is not the vendor board".
            assert!(!r.head_is_not_the_vendor_board());
        }
    }

    #[test]
    fn a_path_that_is_a_directory_is_unreadable_not_absent() {
        // A read error other than "not found" must not be mistaken for "no file".
        let d = Scratch::new("dir");
        let r = read_head_backend(std::slice::from_ref(&d.0));
        assert!(matches!(r, HeadBackendReading::Unreadable { .. }), "{r:?}");
    }

    #[test]
    fn a_plc_file_wins_over_an_unreadable_one_which_wins_over_a_vendor_one() {
        let d = Scratch::new("rank");
        let v = d.file("v.json", text("vendor-udp").as_bytes());
        let j = d.file("j.json", b"{ nope");
        let p = d.file("p.json", text("plc-sim").as_bytes());
        assert!(matches!(
            read_head_backend(&[v.clone(), j.clone()]),
            HeadBackendReading::Unreadable { .. }
        ));
        assert!(matches!(
            read_head_backend(&[j.clone(), v.clone(), p.clone()]),
            HeadBackendReading::Plc { .. }
        ));
        assert!(matches!(read_head_backend(&[p, j, v]), HeadBackendReading::Plc { .. }));
    }
}
