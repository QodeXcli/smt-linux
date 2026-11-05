//! `read_head_backend_here` and `start_head_backend_read_here` against the process's own
//! environment variable and working directory (combined review, items r1-27 and r1-48).
//!
//! This is an integration test of its own so that the process-wide variable and the working
//! directory it changes cannot race the unit tests of the library, which run in another
//! process. It is **one** test function for the same reason: the cases below run one after
//! the other. It reads and writes files in a scratch directory under the system temp
//! directory and sends nothing to any address. ⚠ The E-stop is single-channel, has no
//! external device monitoring and no guard interlock, and needs a person; a green run here
//! measures nothing about a board and is not a safety function.

use smt_link::head_backend::{
    read_head_backend_here, start_head_backend_read_here, HeadBackendReading, BACKEND_FILE_ENV,
    BACKEND_FILE_NAME, READ_DEADLINE,
};
use std::fs;
use std::path::PathBuf;
use std::time::{Duration, Instant};

fn doc(backend: &str) -> String {
    format!(r#"{{"schema":1,"head":{{"backend":"{backend}"}},"plc":{{}},"link":{{}}}}"#)
}

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        let dir = std::env::temp_dir().join(format!("smt-link-hb-here-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        Scratch(dir)
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn the_reading_for_this_process_follows_the_environment_variable_and_the_start_directory() {
    let d = Scratch::new();
    let original_dir = std::env::current_dir().unwrap();
    let plc = d.0.join("plc.json");
    fs::write(&plc, doc("plc-sim")).unwrap();
    let vendor = d.0.join("vendor.json");
    fs::write(&vendor, doc("vendor-udp")).unwrap();

    // 1. The variable names the one file, and the reading is of that file.
    std::env::set_var(BACKEND_FILE_ENV, &plc);
    let r = read_head_backend_here();
    assert_eq!(r, HeadBackendReading::Plc { file: plc.clone(), backend: "plc-sim".to_owned() });
    // The bounded reader gives the same answer.
    assert_eq!(start_head_backend_read_here().wait(), r);

    std::env::set_var(BACKEND_FILE_ENV, &vendor);
    assert_eq!(read_head_backend_here(), HeadBackendReading::VendorUdp { file: vendor.clone() });
    assert_eq!(
        start_head_backend_read_here().wait(),
        HeadBackendReading::VendorUdp { file: vendor.clone() }
    );

    // 2. A variable that names a file that is not there is "no file": it does not fall
    //    back to the start directory or the workspace root.
    std::env::set_var(BACKEND_FILE_ENV, d.0.join("absent.json"));
    assert_eq!(read_head_backend_here(), HeadBackendReading::NoFile);
    assert_eq!(start_head_backend_read_here().wait(), HeadBackendReading::NoFile);

    // 3. An empty variable counts as not set: the start directory is looked in.
    fs::write(d.0.join(BACKEND_FILE_NAME), doc("plc-bench")).unwrap();
    std::env::set_current_dir(&d.0).unwrap();
    std::env::set_var(BACKEND_FILE_ENV, "");
    let want = |r: HeadBackendReading| matches!(&r, HeadBackendReading::Plc { backend, .. } if backend == "plc-bench");
    assert!(want(read_head_backend_here()), "{:?}", read_head_backend_here());
    assert!(want(start_head_backend_read_here().wait()));
    std::env::remove_var(BACKEND_FILE_ENV);
    assert!(want(read_head_backend_here()));
    assert!(want(start_head_backend_read_here().wait()));

    // 4. A path that never answers (a FIFO with no writer) does not hold the bounded
    //    reader longer than its deadline, and reads as Unreadable (which sends).
    #[cfg(unix)]
    {
        let fifo = d.0.join("hb.fifo");
        match std::process::Command::new("mkfifo").arg(&fifo).status() {
            Ok(st) if st.success() => {
                std::env::set_var(BACKEND_FILE_ENV, &fifo);
                let t0 = Instant::now();
                let r = start_head_backend_read_here().wait();
                let took = t0.elapsed();
                assert!(took < READ_DEADLINE + Duration::from_secs(4), "held for {took:?}");
                match r {
                    HeadBackendReading::Unreadable { file, why } => {
                        assert_eq!(file, fifo);
                        assert!(why.contains("did not finish"), "{why}");
                    }
                    other => panic!("expected Unreadable, got {other:?}"),
                }
                // Release the blocked reader so that no thread is left on the FIFO.
                drop(fs::OpenOptions::new().write(true).open(&fifo));
            }
            other => eprintln!("skipped the FIFO case: mkfifo is not available ({other:?})"),
        }
    }
    std::env::remove_var(BACKEND_FILE_ENV);
    std::env::set_current_dir(original_dir).unwrap();
}
