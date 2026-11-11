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
    BACKEND_FILE_NAME,
};
use std::fs;
use std::path::PathBuf;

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
    //    reader longer than a fixed second (regression review, rank 37: the old bound was
    //    READ_DEADLINE + 4 s, which let a deadline of up to about 4.25 s through), and reads
    //    as NoAnswer (which sends) and not as an unreadable file: no file was seen, and the
    //    reading names the places that were looked in (rank 9). The imports are in this
    //    block because only it uses them (rank 50: unused imports on a Windows build).
    #[cfg(unix)]
    {
        use smt_link::head_backend::READ_DEADLINE;
        use std::path::Path;
        use std::time::{Duration, Instant};

        // The shortest wait for a stalled path that the console may have (item 10).
        const STALL_FLOOR: Duration = Duration::from_millis(100);

        let mkfifo = |path: &Path| std::process::Command::new("mkfifo").arg(path).status();
        let fifo = d.0.join("hb.fifo");
        match mkfifo(&fifo) {
            Ok(st) if st.success() => {
                // 4a. The variable names the stalled path alone.
                std::env::set_var(BACKEND_FILE_ENV, &fifo);
                let t0 = Instant::now();
                let r = start_head_backend_read_here().wait();
                let took = t0.elapsed();
                assert!(took < Duration::from_secs(1), "held for {took:?}");
                // The floor, on the deadline that `start_head_backend_read_here` really
                // passes and not only on the constant (re-review of the second fix chain,
                // item 10): a stalled path is waited for at least 100 ms. A deadline of a few
                // milliseconds would make a cold first read of a real file NoAnswer.
                assert!(took >= STALL_FLOOR, "gave up on a stalled path after {took:?}");
                match r {
                    HeadBackendReading::NoAnswer { places, why } => {
                        assert_eq!(places, std::slice::from_ref(&fifo));
                        assert!(why.contains("did not finish"), "{why}");
                        // The reason names the deadline in force.
                        let ms = format!("within {} ms", READ_DEADLINE.as_millis());
                        assert!(why.contains(&ms), "{why} lacks {ms}");
                    }
                    other => panic!("expected NoAnswer, got {other:?}"),
                }
                // Release the blocked reader so that no thread is left on the FIFO.
                drop(fs::OpenOptions::new().write(true).open(&fifo));

                // 4b. No variable: the places are the start directory's file and the
                //     workspace root's, in that order, and the first one stalls.
                std::env::remove_var(BACKEND_FILE_ENV);
                let here = std::env::current_dir().unwrap().join(BACKEND_FILE_NAME);
                fs::remove_file(&here).unwrap();
                assert!(mkfifo(&here).unwrap().success());
                let t0 = Instant::now();
                let r = start_head_backend_read_here().wait();
                let took = t0.elapsed();
                assert!(took < Duration::from_secs(1), "held for {took:?}");
                assert!(took >= STALL_FLOOR, "gave up on a stalled path after {took:?}");
                match r {
                    HeadBackendReading::NoAnswer { places, why } => {
                        let root = Path::new(env!("CARGO_MANIFEST_DIR")).parent().unwrap();
                        assert_eq!(places, [here.clone(), root.join(BACKEND_FILE_NAME)]);
                        assert!(why.contains("did not finish"), "{why}");
                    }
                    other => panic!("expected NoAnswer, got {other:?}"),
                }
                drop(fs::OpenOptions::new().write(true).open(&here));
            }
            other => eprintln!("skipped the FIFO case: mkfifo is not available ({other:?})"),
        }
    }
    std::env::remove_var(BACKEND_FILE_ENV);
    std::env::set_current_dir(original_dir).unwrap();
}
