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
//! # Reading the file in a stop path (combined review, items r1-14 and r1-27)
//!
//! * The bytes are decoded as the server decodes them (`File.ReadAllText`): a UTF-32, a
//!   UTF-16 or the UTF-8 byte order mark is honoured and stripped, and without one the
//!   bytes are UTF-8. A file written with `>` in Windows PowerShell 5.1 is UTF-16LE with a
//!   mark, and the server accepts it. Bytes that do not decode are `Unreadable`. **Exactly
//!   one mark is stripped, in one place**
//!   ([`crate::head_backend::decode_head_backend_bytes`]); a second mark stays in the text
//!   and the JSON parse refuses it, as the server's does, so a file with two marks is
//!   `Unreadable`, which sends the head frame (regression review, rank 10).
//! * A file larger than [`crate::head_backend::MAX_BACKEND_FILE_BYTES`] is `Unreadable`, and is not read past
//!   that size.
//! * **`Unreadable` means a file was opened.** A path that cannot be opened for a reason
//!   other than "not found" (a name below a regular file, a symbolic link loop, a share that
//!   is down, a file the console may not open) is
//!   [`crate::head_backend::HeadBackendReading::NotOpened`]: nothing was seen at the path,
//!   so no line may say that a file is there (re-review of the second fix chain, item 6; the
//!   second chain's rank 9 had taken that claim away from the stalled read only). A path
//!   that is "not found" is no file. Either way the head frame is sent, as before.
//! * **The JSON parse is `serde_json`'s with its defaults, which is stricter than the server
//!   in two places:** a lone surrogate `\u` escape in a string, and nesting of 128 levels or
//!   more. Both read as `Unreadable` (which sends the head frame), with a reason that says
//!   what they are and not "not valid JSON". `tests/head_backend_samples.rs` reads the
//!   shared table of sample files and pins both. The recursion limit is not lifted: stack
//!   safety in a stop path matters more than accepting a document 128 levels deep
//!   (re-review of the second fix chain, item 7).
//! * The console's STOP does not read the file on its own thread of control: it starts
//!   [`crate::head_backend::start_head_backend_read_here`] before it takes its state lock,
//!   and the head step waits for the answer for at most
//!   [`crate::head_backend::READ_DEADLINE`]. A path that does not answer in time (an
//!   unreachable share, a locked file, a FIFO) is
//!   [`crate::head_backend::HeadBackendReading::NoAnswer`], which sends the head frame and
//!   says that the console does not know whether a file is there (regression review, rank
//!   9: it used to be `Unreadable`, whose line says a file is present). The reading thread
//!   is never joined; a stalled read leaks one blocked thread and nothing else.
//!
//! # ⚠ A host check on a file, not a safety function
//!
//! A file edited after the console started is seen only by the next stop, a file in a
//! place this module does not look is not seen at all, and a PLC backend chosen by other
//! means is not seen. The E-stop is single-channel, has no external device monitoring
//! and no guard interlock, and needs a person; nothing here changes that.

use std::io::{ErrorKind, Read};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::time::{Duration, Instant};

/// The environment variable that names the file, as for `camera_service.py` and
/// `test-leds.ps1`.
pub const BACKEND_FILE_ENV: &str = "SMT_HEAD_BACKEND_FILE";

/// The file's name when the variable is not set.
pub const BACKEND_FILE_NAME: &str = "head-backend.json";

/// The most bytes of the file that are read. A real `head-backend.json` is a few hundred
/// bytes; a larger file is `Unreadable` rather than read to its end.
pub const MAX_BACKEND_FILE_BYTES: u64 = 64 * 1024;

/// How long the head step of a stop waits for the file to be read, counted from the start
/// of the reading. A local file answers in microseconds; a path that takes longer than this
/// is read as "cannot tell", which sends the head frame.
///
/// ⚠ **There is a floor as well as a ceiling** (re-review of the second fix chain, item 10).
/// A deadline that is too short turns a cold first read (a virus scan on the first open, a
/// thread start on a busy PC) into [`HeadBackendReading::NoAnswer`] on a machine whose
/// `head-backend.json` names a PLC, and then the console sends `106r` to the address that
/// is no longer the head and says "BOTH boards". The tests hold the value between 100 ms and
/// 500 ms (`the_read_deadline_is_long_enough_for_a_cold_local_read` and
/// `the_read_deadline_is_short_enough_to_stand_in_front_of_a_stop`).
pub const READ_DEADLINE: Duration = Duration::from_millis(250);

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
    /// A file was **opened** and the console cannot tell what it says (it is larger than
    /// [`MAX_BACKEND_FILE_BYTES`], reading it failed after the open, its bytes do not decode,
    /// or its text is not understood), so something is there at the path.
    /// ⚠ A path that could not be opened is [`HeadBackendReading::NotOpened`], not this: its
    /// line must not say that a file is present (re-review of the second fix chain, item 6).
    Unreadable {
        /// The file.
        file: PathBuf,
        /// Why not, in words.
        why: String,
    },
    /// The console tried to open this path and could not, for a reason other than "not
    /// found" (a name below a regular file, a symbolic link loop, a share that is down, a file
    /// it may not open). Nothing was seen at the path, so the console does not know that a
    /// file is there, and a line that says one is present would be false. It is a "cannot
    /// tell" like [`HeadBackendReading::Unreadable`] and [`HeadBackendReading::NoAnswer`]: it
    /// does not read as a PLC, so the head frame is sent.
    NotOpened {
        /// The path that could not be opened.
        file: PathBuf,
        /// The operating system's error, in words (for example "Not a directory (os error
        /// 20)").
        why: String,
    },
    /// The read did not come back in time (a path that stalls, a thread that could not be
    /// started or that stopped without an answer), so the console does not know whether a
    /// file is there at all. ⚠ This is not [`HeadBackendReading::Unreadable`]: no file has
    /// been seen, and a line that says one is present would be false.
    NoAnswer {
        /// The places the console looks in, in order (the paths the read was given).
        places: Vec<PathBuf>,
        /// Why there is no answer, in words.
        why: String,
    },
}

impl HeadBackendReading {
    /// Does this reading say the head is not the vendor head board? Only a positive
    /// reading of a PLC backend does. ⚠ An unreadable file does not, and neither does a
    /// path that could not be opened or a read that did not come back: a stop is not
    /// dropped on a file the console cannot understand or has not been able to read (see
    /// `soft_stop`).
    #[must_use]
    pub const fn head_is_not_the_vendor_board(&self) -> bool {
        matches!(self, HeadBackendReading::Plc { .. })
    }

    /// How firmly a reading says the head is not the vendor board, for choosing between
    /// the files found in several places: a PLC file beats an unreadable one, which beats
    /// a vendor one, which beats none. (`NotOpened` and `NoAnswer` rank with `Unreadable`:
    /// they are also a "cannot tell". `read_head_backend` never produces `NoAnswer`; the
    /// bounded reader does.)
    const fn rank(&self) -> u8 {
        match self {
            HeadBackendReading::Plc { .. } => 3,
            HeadBackendReading::Unreadable { .. }
            | HeadBackendReading::NotOpened { .. }
            | HeadBackendReading::NoAnswer { .. } => 2,
            HeadBackendReading::VendorUdp { .. } => 1,
            HeadBackendReading::NoFile => 0,
        }
    }
}

/// The nesting depth from which this console does not read a document, counting the
/// top-level object as level 1: `serde_json` refuses the 128th level (its recursion limit,
/// which is left at its default on purpose: see [`classify_head_backend_text`]). The
/// server (pwsh 7.4.14: observed to 1001 levels) and `camera_service.py` (which refuses
/// only beyond 1024 levels, `docs/HEAD-BACKEND.md` section 3.6) read deeper, so this is a
/// place where the console is stricter than they are (re-review of the second fix chain,
/// item 7).
const NESTING_REFUSED_FROM: usize = 128;

/// The reason for a parse failure, in words. Two failures are valid JSON to the server
/// (pwsh 7.4.14 resolves both documents) and are refused only by this console's parser: the
/// recursion limit and a lone surrogate `\u` escape. They are said as what they are and not
/// as "not valid JSON" (re-review of the second fix chain, item 7). The match is on the
/// parser's own wording; a parser that words either differently falls back to the generic
/// reason, which is the same reading (`Unreadable`) and the same frames, only less exact.
fn parse_failure_reason(e: &serde_json::Error) -> String {
    let said = e.to_string();
    if said.starts_with("recursion limit exceeded") {
        format!(
            "it nests {NESTING_REFUSED_FROM} levels deep or more, which this console does \
             not read, so that reading it cannot overflow the stack ({said})"
        )
    } else if said.starts_with("lone leading surrogate in hex escape")
        || said.starts_with("unexpected end of hex escape")
    {
        format!(
            "it holds a \\u escape for half of a surrogate pair, which this console does \
             not read ({said})"
        )
    } else {
        format!("it is not valid JSON ({said})")
    }
}

/// Read what a file's text says about the head. Pure.
///
/// The text is taken as it is: a byte order mark is stripped by
/// [`decode_head_backend_bytes`], once, and not here, so a U+FEFF that reaches this function
/// is part of the text and the JSON parse refuses it (regression review, rank 10).
///
/// The parse is `serde_json`'s with its defaults, and that is **stricter than the server in
/// two places** (re-review of the second fix chain, item 7): a lone surrogate `\u` escape
/// in a string, and nesting of 128 levels or more. Both read as an error, which is
/// `Unreadable` to a caller and sends the head frame. The recursion limit is **not** lifted:
/// the file may be 64 KiB, and stack safety in a stop path matters more than accepting a
/// document 128 levels deep.
///
/// # Errors
/// The reason, in words, when the text does not name a backend this module understands:
/// not JSON, not an object, no `head` object, no `head.backend` string, or a name that is
/// neither `vendor-udp` nor begins `plc-`; or JSON this console does not read (the two
/// cases above). The name test is exact and case-sensitive, as the resolver's and
/// `test-leds.ps1`'s are.
pub fn classify_head_backend_text(text: &str) -> Result<NamedBackend, String> {
    let doc: serde_json::Value =
        serde_json::from_str(text).map_err(|e| parse_failure_reason(&e))?;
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

/// The text of the bytes of a `head-backend.json`, decoded as the server decodes them
/// (`System.IO.File.ReadAllText`). Pure.
///
/// A UTF-32 byte order mark (`FF FE 00 00`, `00 00 FE FF`), a UTF-16 one (`FF FE`,
/// `FE FF`) or the UTF-8 one (`EF BB BF`) is honoured and stripped; without one the bytes
/// are UTF-8. (`camera_service.py` decodes the same way.) **Exactly one mark is stripped,
/// and this is the only place that strips one:** a second mark is a U+FEFF at the start of
/// the returned text, which [`classify_head_backend_text`] does not skip, as the server's
/// JSON parse does not.
///
/// # Errors
/// The reason, in words, when the bytes do not decode: invalid UTF-8, an odd number of
/// bytes in UTF-16, a length that is not a multiple of four in UTF-32, an unpaired
/// surrogate, or a code point that is not a character. The server would carry a
/// replacement character into its JSON parse and refuse the file there; here it is
/// `Unreadable` at once, which is the same outcome for a stop.
pub fn decode_head_backend_bytes(bytes: &[u8]) -> Result<String, String> {
    if let Some(body) = bytes.strip_prefix(&[0xFF, 0xFE, 0x00, 0x00]) {
        return decode_utf32(body, false);
    }
    if let Some(body) = bytes.strip_prefix(&[0x00, 0x00, 0xFE, 0xFF]) {
        return decode_utf32(body, true);
    }
    if let Some(body) = bytes.strip_prefix(&[0xFF, 0xFE]) {
        return decode_utf16(body, false);
    }
    if let Some(body) = bytes.strip_prefix(&[0xFE, 0xFF]) {
        return decode_utf16(body, true);
    }
    let body = bytes.strip_prefix(&[0xEF, 0xBB, 0xBF]).unwrap_or(bytes);
    std::str::from_utf8(body).map(str::to_owned).map_err(|_| "it is not valid UTF-8".to_owned())
}

fn decode_utf16(body: &[u8], big_endian: bool) -> Result<String, String> {
    if body.len() % 2 != 0 {
        return Err("it is UTF-16 with an odd number of bytes".to_owned());
    }
    let convert: fn([u8; 2]) -> u16 =
        if big_endian { u16::from_be_bytes } else { u16::from_le_bytes };
    let units: Vec<u16> =
        body.chunks_exact(2).filter_map(|c| <[u8; 2]>::try_from(c).ok()).map(convert).collect();
    String::from_utf16(&units).map_err(|_| "it is not valid UTF-16".to_owned())
}

fn decode_utf32(body: &[u8], big_endian: bool) -> Result<String, String> {
    if body.len() % 4 != 0 {
        return Err("it is UTF-32 with a length that is not a multiple of four".to_owned());
    }
    let convert: fn([u8; 4]) -> u32 =
        if big_endian { u32::from_be_bytes } else { u32::from_le_bytes };
    let mut out = String::with_capacity(body.len() / 4);
    for quad in body.chunks_exact(4).filter_map(|c| <[u8; 4]>::try_from(c).ok()) {
        out.push(char::from_u32(convert(quad)).ok_or_else(|| "it is not valid UTF-32".to_owned())?);
    }
    Ok(out)
}

/// What `read_capped` found in a file it opened.
enum Capped {
    /// The whole file, at most [`MAX_BACKEND_FILE_BYTES`] bytes.
    Bytes(Vec<u8>),
    /// More than [`MAX_BACKEND_FILE_BYTES`] bytes.
    TooLarge,
}

/// Which step of reading a file failed. The two are kept apart because only a successful
/// open says that something is at the path (re-review of the second fix chain, item 6).
enum ReadFailure {
    /// The open failed: nothing was seen at the path.
    Open(std::io::Error),
    /// The file was opened and reading it failed.
    Read(std::io::Error),
}

/// Read at most [`MAX_BACKEND_FILE_BYTES`] of a file, and say when there was more.
fn read_capped(file: &Path) -> Result<Capped, ReadFailure> {
    let mut f = std::fs::File::open(file).map_err(ReadFailure::Open)?;
    let mut bytes = Vec::new();
    f.by_ref()
        .take(MAX_BACKEND_FILE_BYTES + 1)
        .read_to_end(&mut bytes)
        .map_err(ReadFailure::Read)?;
    if bytes.len() as u64 > MAX_BACKEND_FILE_BYTES {
        return Ok(Capped::TooLarge);
    }
    Ok(Capped::Bytes(bytes))
}

/// Read the files at `candidates` and say what the head is. Reads files; sends nothing.
///
/// A path with no file is skipped. A path that cannot be **opened**, for a reason other
/// than "not found", is `NotOpened`: nothing was seen there, and no line may say a file is
/// present (re-review of the second fix chain, item 6). A file that was opened and cannot
/// be read, that is larger than [`MAX_BACKEND_FILE_BYTES`], or whose bytes or text are not
/// understood, is `Unreadable`. If several files are found the firmest answer wins: a PLC
/// file over an unreadable or unopenable one over a vendor one. ⚠ This call can block as
/// long as the file system does; a stop path must not call it directly, see
/// [`start_head_backend_read_here`].
#[must_use]
pub fn read_head_backend(candidates: &[PathBuf]) -> HeadBackendReading {
    let mut best = HeadBackendReading::NoFile;
    for file in candidates {
        let found = match read_capped(file) {
            Err(ReadFailure::Open(e) | ReadFailure::Read(e)) if e.kind() == ErrorKind::NotFound => {
                continue
            }
            Err(ReadFailure::Open(e)) => {
                HeadBackendReading::NotOpened { file: file.clone(), why: e.to_string() }
            }
            Err(ReadFailure::Read(e)) => HeadBackendReading::Unreadable {
                file: file.clone(),
                why: format!("it could not be read ({e})"),
            },
            Ok(Capped::TooLarge) => HeadBackendReading::Unreadable {
                file: file.clone(),
                why: format!("it is larger than {MAX_BACKEND_FILE_BYTES} bytes"),
            },
            Ok(Capped::Bytes(bytes)) => match decode_head_backend_bytes(&bytes) {
                Err(why) => HeadBackendReading::Unreadable { file: file.clone(), why },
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

/// The workspace root this crate was built in (the parent of `smt-link`), which is where
/// the server reads the file, beside `webui-server.ps1`.
fn workspace_root() -> Option<&'static Path> {
    Path::new(env!("CARGO_MANIFEST_DIR")).parent()
}

/// The places to look for this process given the environment variable's value: the
/// variable, the directory it was started from, and the workspace root it was built in.
/// Opens no file (the working directory is the process's own state).
fn places_here(env_value: Option<&str>) -> Vec<PathBuf> {
    let start_dir = std::env::current_dir().ok();
    head_backend_candidates(env_value, start_dir.as_deref(), workspace_root())
}

/// The reading for this process given the environment variable's value.
fn read_head_backend_with_env(env_value: Option<&str>) -> HeadBackendReading {
    read_head_backend(&places_here(env_value))
}

/// The reading for this process: the environment variable, the directory it was started
/// from, and the workspace root it was built in. Reads files; sends nothing.
///
/// ⚠ This blocks as long as the file system does and is **not** for a stop path; the
/// console's STOP uses [`start_head_backend_read_here`].
#[must_use]
pub fn read_head_backend_here() -> HeadBackendReading {
    read_head_backend_with_env(std::env::var(BACKEND_FILE_ENV).ok().as_deref())
}

/// A read of the head backend file that is running on a thread of its own, and the means
/// to wait for it for a bounded time (combined review, item r1-27).
///
/// Start it before taking any lock the stop needs, hand [`PendingHeadBackendRead::wait`] to
/// the soft stop as its backend reader, and the head step waits at most the deadline, counted
/// from the start. The thread is never joined.
#[derive(Debug)]
pub struct PendingHeadBackendRead {
    rx: mpsc::Receiver<HeadBackendReading>,
    started: Instant,
    deadline: Duration,
    places: Vec<PathBuf>,
    spawn_error: Option<String>,
}

impl PendingHeadBackendRead {
    /// Run `job` on a thread of its own. `places` are the paths the reading is reported
    /// against when `job` does not answer (they should be the paths `job` reads);
    /// `deadline` is how long [`Self::wait`] may take, counted from now. Does not wait for
    /// `job`.
    #[must_use]
    pub fn start<F>(places: Vec<PathBuf>, deadline: Duration, job: F) -> Self
    where
        F: FnOnce() -> HeadBackendReading + Send + 'static,
    {
        let (tx, rx) = mpsc::channel();
        let started = Instant::now();
        let spawned =
            std::thread::Builder::new().name("head-backend-read".to_owned()).spawn(move || {
                let _ = tx.send(job());
            });
        let spawn_error = spawned.err().map(|e| e.to_string());
        Self { rx, started, deadline, places, spawn_error }
    }

    /// The reading, or [`HeadBackendReading::NoAnswer`] if there is none in time. An answer
    /// that has already arrived is used whatever the time. A timeout, a thread that could
    /// not be started and a thread that stopped without answering are all `NoAnswer`, which
    /// names the places and the cause, says no file was seen, and sends the head frame
    /// (regression review, rank 9: they used to be `Unreadable`, whose line says a file is
    /// present).
    #[must_use]
    pub fn wait(self) -> HeadBackendReading {
        let no_answer =
            |why: String| HeadBackendReading::NoAnswer { places: self.places.clone(), why };
        if let Some(e) = &self.spawn_error {
            return no_answer(format!("the thread that reads it could not be started ({e})"));
        }
        let left = self.deadline.saturating_sub(self.started.elapsed());
        match self.rx.recv_timeout(left) {
            Ok(reading) => reading,
            Err(RecvTimeoutError::Timeout) => no_answer(format!(
                "reading it did not finish within {} ms",
                self.deadline.as_millis()
            )),
            Err(RecvTimeoutError::Disconnected) => {
                no_answer("the thread that reads it stopped without an answer".to_owned())
            }
        }
    }
}

/// Start the read of the head backend file for this process (the environment variable, the
/// directory the console was started from, the workspace root it was built in) on a thread
/// of its own, with the deadline [`READ_DEADLINE`]. Returns at once. Reads files on that
/// thread; sends nothing. The places are worked out here, once, without opening a file, and
/// the thread reads exactly those places, so a read that does not come back is reported
/// against the places it was given (regression review, rank 9).
#[must_use]
pub fn start_head_backend_read_here() -> PendingHeadBackendRead {
    let env_value = std::env::var(BACKEND_FILE_ENV).ok();
    let places = places_here(env_value.as_deref());
    let to_read = places.clone();
    PendingHeadBackendRead::start(places, READ_DEADLINE, move || read_head_backend(&to_read))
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
        // One mark, as a file carries it: the bytes are decoded (the one place a mark is
        // stripped, regression review, rank 10) and the text is then classified.
        let decoded = decode_head_backend_bytes(&utf8_with_mark(&text("plc-sim"))).unwrap();
        assert_eq!(
            classify_head_backend_text(&decoded),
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
        // A read error other than "not found" must not be mistaken for "no file". Which
        // reading it is depends on the platform (re-review of the second fix chain, item 6):
        // on unix the open of a directory succeeds and the read fails, so something is there
        // and the reading is Unreadable; on Windows the open fails, so it is NotOpened.
        let d = Scratch::new("dir");
        let r = read_head_backend(std::slice::from_ref(&d.0));
        assert!(
            matches!(
                r,
                HeadBackendReading::Unreadable { .. } | HeadBackendReading::NotOpened { .. }
            ),
            "{r:?}"
        );
        #[cfg(unix)]
        match &r {
            HeadBackendReading::Unreadable { file, why } => {
                assert_eq!(file, &d.0);
                assert!(why.contains("it could not be read (Is a directory"), "{why}");
            }
            other => panic!("expected Unreadable on unix, got {other:?}"),
        }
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

    // ---- combined review fixes (rust group): items r1-14, r1-27 and r1-48 ----

    /// The bytes of `t` as Windows PowerShell 5.1's `>` writes them: UTF-16LE with a mark.
    fn utf16le_with_mark(t: &str) -> Vec<u8> {
        let mut v = vec![0xFF, 0xFE];
        for u in t.encode_utf16() {
            v.extend_from_slice(&u.to_le_bytes());
        }
        v
    }

    fn utf16be_with_mark(t: &str) -> Vec<u8> {
        let mut v = vec![0xFE, 0xFF];
        for u in t.encode_utf16() {
            v.extend_from_slice(&u.to_be_bytes());
        }
        v
    }

    fn utf32le_with_mark(t: &str) -> Vec<u8> {
        let mut v = vec![0xFF, 0xFE, 0x00, 0x00];
        for c in t.chars() {
            v.extend_from_slice(&u32::from(c).to_le_bytes());
        }
        v
    }

    fn utf32be_with_mark(t: &str) -> Vec<u8> {
        let mut v = vec![0x00, 0x00, 0xFE, 0xFF];
        for c in t.chars() {
            v.extend_from_slice(&u32::from(c).to_be_bytes());
        }
        v
    }

    fn utf8_with_mark(t: &str) -> Vec<u8> {
        let mut v = vec![0xEF, 0xBB, 0xBF];
        v.extend_from_slice(t.as_bytes());
        v
    }

    #[test]
    fn every_byte_order_mark_the_server_honours_decodes_to_the_same_text() {
        // Combined review, item r1-14: the server's File.ReadAllText honours all five; the
        // console used String::from_utf8 and called a UTF-16 file Unreadable.
        let t = text("plc-sim");
        let same = [
            ("plain UTF-8", t.clone().into_bytes()),
            ("UTF-8 with a mark", utf8_with_mark(&t)),
            ("UTF-16LE with a mark", utf16le_with_mark(&t)),
            ("UTF-16BE with a mark", utf16be_with_mark(&t)),
            ("UTF-32LE with a mark", utf32le_with_mark(&t)),
            ("UTF-32BE with a mark", utf32be_with_mark(&t)),
        ];
        for (what, bytes) in same {
            assert_eq!(decode_head_backend_bytes(&bytes).as_deref(), Ok(t.as_str()), "{what}");
        }
    }

    #[test]
    fn bytes_that_do_not_decode_are_an_error_with_a_reason() {
        let cases: [(&str, Vec<u8>, &str); 5] = [
            ("lone 0xFF", vec![0x7B, 0xFF, 0x7D], "not valid UTF-8"),
            ("odd UTF-16", vec![0xFF, 0xFE, 0x7B], "odd number of bytes"),
            ("unpaired surrogate", vec![0xFF, 0xFE, 0x00, 0xD8, 0x41, 0x00], "not valid UTF-16"),
            ("short UTF-32", vec![0xFF, 0xFE, 0x00, 0x00, 0x7B], "multiple of four"),
            (
                "UTF-32 past the last code point",
                vec![0xFF, 0xFE, 0x00, 0x00, 0x00, 0x00, 0x11, 0x00],
                "not valid UTF-32",
            ),
        ];
        for (what, bytes, want) in cases {
            let e = decode_head_backend_bytes(&bytes).unwrap_err();
            assert!(e.contains(want), "{what}: {e:?} lacks {want:?}");
        }
    }

    #[test]
    fn a_file_in_each_encoding_reads_as_the_backend_it_names() {
        let d = Scratch::new("enc");
        for (enc, make) in [
            ("utf16le", utf16le_with_mark as fn(&str) -> Vec<u8>),
            ("utf16be", utf16be_with_mark),
            ("utf32le", utf32le_with_mark),
            ("utf32be", utf32be_with_mark),
            ("utf8bom", utf8_with_mark),
        ] {
            let p = d.file(&format!("p-{enc}.json"), &make(&text("plc-sim")));
            let v = d.file(&format!("v-{enc}.json"), &make(&text("vendor-udp")));
            let rp = read_head_backend(std::slice::from_ref(&p));
            assert_eq!(
                rp,
                HeadBackendReading::Plc { file: p, backend: "plc-sim".to_owned() },
                "{enc}"
            );
            assert!(rp.head_is_not_the_vendor_board(), "{enc}");
            let rv = read_head_backend(std::slice::from_ref(&v));
            assert_eq!(rv, HeadBackendReading::VendorUdp { file: v }, "{enc}");
        }
    }

    #[test]
    fn a_truncated_utf16_file_is_unreadable_and_not_a_backend() {
        let d = Scratch::new("trunc");
        let mut bytes = utf16le_with_mark(&text("plc-sim"));
        bytes.pop();
        let f = d.file("t.json", &bytes);
        match read_head_backend(std::slice::from_ref(&f)) {
            HeadBackendReading::Unreadable { why, .. } => {
                assert!(why.contains("odd number of bytes"), "{why}");
            }
            other => panic!("expected Unreadable, got {other:?}"),
        }
    }

    /// A file of exactly `len` bytes that is one valid `plc-sim` document.
    fn padded_document(len: usize) -> Vec<u8> {
        let head = br#"{"head":{"backend":"plc-sim"},"pad":""#;
        let tail = br#""}"#;
        assert!(len > head.len() + tail.len());
        let mut v = head.to_vec();
        v.resize(len - tail.len(), b'x');
        v.extend_from_slice(tail);
        assert_eq!(v.len(), len);
        v
    }

    #[test]
    fn a_file_over_the_size_cap_is_unreadable_and_one_at_the_cap_is_read() {
        // Combined review, item r1-27: std::fs::read had no cap. A file over 64 KiB is not
        // read to its end and is not a backend, valid JSON or not.
        let d = Scratch::new("cap");
        let cap = usize::try_from(MAX_BACKEND_FILE_BYTES).unwrap();
        let at = d.file("at.json", &padded_document(cap));
        assert!(matches!(
            read_head_backend(std::slice::from_ref(&at)),
            HeadBackendReading::Plc { .. }
        ));
        let over = d.file("over.json", &padded_document(cap + 1));
        match read_head_backend(std::slice::from_ref(&over)) {
            HeadBackendReading::Unreadable { why, .. } => {
                assert!(why.contains("larger than 65536 bytes"), "{why}");
            }
            other => panic!("expected Unreadable, got {other:?}"),
        }
    }

    fn pending(
        deadline: Duration,
        job: impl FnOnce() -> HeadBackendReading + Send + 'static,
    ) -> PendingHeadBackendRead {
        PendingHeadBackendRead::start(vec![PathBuf::from("head-backend.json")], deadline, job)
    }

    #[test]
    fn a_reader_that_blocks_is_no_answer_at_the_deadline_and_the_caller_is_not_held() {
        // Combined review, item r1-27: the head step must not wait for ever on a file read.
        let (release, hold) = mpsc::channel::<()>();
        let p = pending(Duration::from_millis(120), move || {
            let _ = hold.recv(); // blocks until the test lets go
            HeadBackendReading::NoFile
        });
        let t0 = Instant::now();
        let r = p.wait();
        let took = t0.elapsed();
        match &r {
            HeadBackendReading::NoAnswer { places, why } => {
                assert_eq!(places, &[PathBuf::from("head-backend.json")]);
                assert!(why.contains("did not finish within 120 ms"), "{why}");
            }
            other => panic!("expected NoAnswer, got {other:?}"),
        }
        // Not read as a PLC, so the head frame is sent (the direction is unchanged).
        assert!(!r.head_is_not_the_vendor_board());
        assert!(took >= Duration::from_millis(100), "returned early: {took:?}");
        assert!(took < Duration::from_secs(5), "was held by the reader: {took:?}");
        drop(release);
    }

    #[test]
    fn the_deadline_counts_from_the_start_not_from_the_wait() {
        let (release, hold) = mpsc::channel::<()>();
        let p = pending(Duration::from_millis(150), move || {
            let _ = hold.recv();
            HeadBackendReading::NoFile
        });
        std::thread::sleep(Duration::from_millis(250)); // e.g. the state lock was contended
        let t0 = Instant::now();
        let r = p.wait();
        assert!(matches!(r, HeadBackendReading::NoAnswer { .. }), "{r:?}");
        assert!(t0.elapsed() < Duration::from_millis(100), "waited again: {:?}", t0.elapsed());
        drop(release);
    }

    #[test]
    fn an_answer_that_has_arrived_is_used_even_when_the_deadline_has_passed() {
        let p = pending(Duration::ZERO, || plc_reading("plc-bench"));
        std::thread::sleep(Duration::from_millis(250));
        assert!(
            matches!(p.wait(), HeadBackendReading::Plc { backend, .. } if backend == "plc-bench")
        );
    }

    fn plc_reading(name: &str) -> HeadBackendReading {
        HeadBackendReading::Plc { file: PathBuf::from("hb.json"), backend: name.to_owned() }
    }

    #[test]
    fn a_reader_that_panics_is_no_answer() {
        let p = pending(Duration::from_secs(5), || -> HeadBackendReading { panic!("test panic") });
        let t0 = Instant::now();
        match p.wait() {
            HeadBackendReading::NoAnswer { why, .. } => {
                assert!(why.contains("stopped without an answer"), "{why}");
            }
            other => panic!("expected NoAnswer, got {other:?}"),
        }
        assert!(t0.elapsed() < Duration::from_secs(4), "waited out the deadline");
    }

    #[cfg(unix)]
    #[test]
    fn a_fifo_with_no_writer_does_not_hold_the_head_step() {
        // The reproduction of item r1-27: opening a FIFO for reading blocks until a writer
        // appears, so std::fs::read on it never returns.
        let d = Scratch::new("fifo");
        let fifo = d.0.join("hb.fifo");
        match std::process::Command::new("mkfifo").arg(&fifo).status() {
            Ok(st) if st.success() => {}
            other => {
                eprintln!("skipped: mkfifo is not available here ({other:?})");
                return;
            }
        }
        let job_path = fifo.clone();
        let p = PendingHeadBackendRead::start(
            vec![fifo.clone()],
            Duration::from_millis(150),
            move || read_head_backend(&[job_path]),
        );
        let t0 = Instant::now();
        let r = p.wait();
        assert!(t0.elapsed() < Duration::from_secs(5), "was held by the FIFO");
        match r {
            HeadBackendReading::NoAnswer { places, why } => {
                assert_eq!(places, std::slice::from_ref(&fifo));
                assert!(why.contains("did not finish"), "{why}");
            }
            other => panic!("expected NoAnswer, got {other:?}"),
        }
        // Let the blocked reader go, so that no thread is left waiting on the FIFO: a
        // writer that opens and closes gives it an empty file.
        drop(fs::OpenOptions::new().write(true).open(&fifo));
    }

    #[test]
    fn the_workspace_root_is_the_folder_that_holds_webui_server() {
        // Combined review, item r1-48: the root candidate is where the server reads the
        // file, beside webui-server.ps1. Replacing the lookup with None kept the suite green.
        let root = workspace_root().expect("smt-link sits inside a workspace");
        assert!(
            root.join("webui-server.ps1").is_file(),
            "{} has no webui-server.ps1",
            root.display()
        );
        let c = head_backend_candidates(None, None, workspace_root());
        assert_eq!(c, vec![root.join(BACKEND_FILE_NAME)]);
    }

    #[test]
    fn a_timeout_names_the_places_it_was_started_with() {
        // Not the process-wide variable (the environment variable is tested in tests/head_backend_here.rs, a
        // process of its own); the job and the places are given directly.
        let places = vec![PathBuf::from("/x/hb.json"), PathBuf::from("/y/hb.json")];
        let p = PendingHeadBackendRead::start(places.clone(), Duration::from_millis(50), || {
            std::thread::sleep(Duration::from_millis(400));
            HeadBackendReading::NoFile
        });
        match p.wait() {
            HeadBackendReading::NoAnswer { places: got, .. } => assert_eq!(got, places),
            other => panic!("expected NoAnswer, got {other:?}"),
        }
    }

    // ---- regression review fixes (rust group): ranks 9, 10 and 37 ----

    /// Writes a text as the bytes of one encoding, behind that encoding's mark.
    type EncodeWithMark = fn(&str) -> Vec<u8>;

    /// The five encodings whose mark the server honours, each as the bytes of a document
    /// behind its own mark.
    fn marked_encodings() -> [(&'static str, EncodeWithMark); 5] {
        [
            ("UTF-8", utf8_with_mark),
            ("UTF-16LE", utf16le_with_mark),
            ("UTF-16BE", utf16be_with_mark),
            ("UTF-32LE", utf32le_with_mark),
            ("UTF-32BE", utf32be_with_mark),
        ]
    }

    #[test]
    fn two_byte_order_marks_are_unreadable_in_every_encoding() {
        // Regression review, rank 10: the decoder stripped the mark and the classifier
        // stripped a leading U+FEFF again, so a second mark was skipped. The server strips
        // one mark (File.ReadAllText) and refuses the second, so a `plc-*` file with two
        // marks was read by its name here and the head 106r was dropped for a file the
        // server refuses. It is Unreadable again, which sends.
        let d = Scratch::new("twomarks");
        for (enc, make) in marked_encodings() {
            let doubled = format!("\u{feff}{}", text("plc-sim"));
            let bytes = make(&doubled);
            // The decoder strips exactly one mark and leaves the second in the text.
            let decoded = decode_head_backend_bytes(&bytes).unwrap();
            assert_eq!(decoded, doubled, "{enc}: exactly one mark is stripped");
            let p = d.file(&format!("two-{enc}.json"), &bytes);
            let r = read_head_backend(std::slice::from_ref(&p));
            match &r {
                HeadBackendReading::Unreadable { file, why } => {
                    assert_eq!(file, &p, "{enc}");
                    assert!(why.contains("not valid JSON"), "{enc}: {why}");
                }
                other => panic!("{enc}: expected Unreadable, got {other:?}"),
            }
            // ⚠ Unreadable is not "the head is not the vendor board": the head frame is sent.
            assert!(!r.head_is_not_the_vendor_board(), "{enc}");
        }
    }

    #[test]
    fn one_byte_order_mark_still_reads_in_every_encoding() {
        // The other side of rank 10: one mark is a mark, in each encoding.
        let d = Scratch::new("onemark");
        for (enc, make) in marked_encodings() {
            let p = d.file(&format!("one-{enc}.json"), &make(&text("plc-sim")));
            let r = read_head_backend(std::slice::from_ref(&p));
            assert!(r.head_is_not_the_vendor_board(), "{enc}: {r:?}");
        }
    }

    #[test]
    fn a_thread_that_could_not_be_started_is_no_answer_with_its_cause() {
        // Regression review, rank 9: the third cause, which had no test. The struct is built
        // directly, as the thread cannot be made to fail to start from here.
        let (_tx, rx) = mpsc::channel::<HeadBackendReading>();
        let p = PendingHeadBackendRead {
            rx,
            started: Instant::now(),
            deadline: Duration::from_secs(5),
            places: vec![PathBuf::from("/x/hb.json")],
            spawn_error: Some("out of threads".to_owned()),
        };
        let t0 = Instant::now();
        match p.wait() {
            HeadBackendReading::NoAnswer { places, why } => {
                assert_eq!(places, [PathBuf::from("/x/hb.json")]);
                assert!(why.contains("could not be started (out of threads)"), "{why}");
            }
            other => panic!("expected NoAnswer, got {other:?}"),
        }
        assert!(t0.elapsed() < Duration::from_secs(1), "waited although no thread ran");
    }

    #[test]
    fn a_read_that_did_not_come_back_sends_and_is_not_an_unreadable_file() {
        // `NoAnswer` is "cannot tell" like `Unreadable`: it does not read as a PLC, so the
        // head frame is sent. It is a different reading, because no file was seen.
        let r = HeadBackendReading::NoAnswer {
            places: vec![PathBuf::from("/x/hb.json")],
            why: "reading it did not finish within 250 ms".to_owned(),
        };
        assert!(!r.head_is_not_the_vendor_board());
        assert_eq!(r.rank(), 2);
        let u = HeadBackendReading::Unreadable {
            file: PathBuf::from("/x/hb.json"),
            why: String::new(),
        };
        assert_ne!(r, u);
        assert_eq!(r.rank(), u.rank());
    }

    #[test]
    fn the_read_deadline_is_short_enough_to_stand_in_front_of_a_stop() {
        // Regression review, rank 37: nothing asserted the value. The head step of a stop
        // waits this long behind the console's state lock when a path stalls, so a later
        // edit that raises it must fail a test and not slip through.
        assert!(!READ_DEADLINE.is_zero(), "a zero deadline reads nothing");
        assert!(READ_DEADLINE <= Duration::from_millis(500), "{READ_DEADLINE:?}");
    }

    #[test]
    fn the_text_classifier_does_not_skip_a_mark() {
        // The mark is stripped in one place, the byte decoder. A U+FEFF that reaches the
        // classifier is part of the text, and a JSON parse refuses it.
        let e = classify_head_backend_text(&format!("\u{feff}{}", text("plc-sim"))).unwrap_err();
        assert!(e.contains("not valid JSON"), "{e}");
    }

    // ---- re-review of the second fix chain (rust group): items 6, 7 and 10 ----

    /// A `plc-sim` document whose `link` holds `levels - 1` nested arrays, so that the whole
    /// document is `levels` deep counting the top-level object as level 1.
    fn plc_document_nested_to(levels: usize) -> String {
        let arrays = levels - 1;
        format!(
            r#"{{"schema":1,"head":{{"backend":"plc-sim"}},"link":{}{}}}"#,
            "[".repeat(arrays),
            "]".repeat(arrays)
        )
    }

    #[cfg(unix)]
    #[test]
    fn an_open_error_other_than_not_found_is_not_opened_and_names_the_path_and_the_error() {
        // Item 6: a name below a regular file (ENOTDIR) and a symbolic link loop (ELOOP) are
        // paths where nothing was seen. They used to read Unreadable, whose line says a
        // file is present.
        let d = Scratch::new("notopened");
        let plain = d.file("plain-file", b"x");
        let below = plain.join(BACKEND_FILE_NAME);
        let (a, b) = (d.0.join("a"), d.0.join("b"));
        std::os::unix::fs::symlink(&b, &a).unwrap();
        std::os::unix::fs::symlink(&a, &b).unwrap();
        for (what, path, os_error) in
            [("ENOTDIR", below, "os error 20"), ("ELOOP", a, "os error 40")]
        {
            let r = read_head_backend(std::slice::from_ref(&path));
            match &r {
                HeadBackendReading::NotOpened { file, why } => {
                    assert_eq!(file, &path, "{what}");
                    assert!(why.contains(os_error), "{what}: {why}");
                    assert!(!why.contains("could not be read"), "{what}: {why}");
                }
                other => panic!("{what}: expected NotOpened, got {other:?}"),
            }
            // ⚠ A "cannot tell": it is not a PLC reading, so the head frame is sent.
            assert!(!r.head_is_not_the_vendor_board(), "{what}");
            assert_eq!(r.rank(), 2, "{what}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn an_unopenable_path_ranks_with_the_other_cannot_tells_and_below_a_plc_file() {
        let d = Scratch::new("notopenedrank");
        let plain = d.file("plain-file", b"x");
        let below = plain.join(BACKEND_FILE_NAME);
        let v = d.file("v.json", text("vendor-udp").as_bytes());
        let p = d.file("p.json", text("plc-sim").as_bytes());
        // It is firmer than a vendor file and than no file, in either order.
        for order in [[below.clone(), v.clone()], [v.clone(), below.clone()]] {
            let r = read_head_backend(&order);
            assert!(matches!(r, HeadBackendReading::NotOpened { .. }), "{order:?} gave {r:?}");
        }
        // A PLC file beats it, in either order: the head frame is dropped only on a positive
        // reading of a PLC name.
        for order in [[below.clone(), p.clone()], [p.clone(), below.clone()]] {
            let r = read_head_backend(&order);
            assert!(r.head_is_not_the_vendor_board(), "{order:?} gave {r:?}");
        }
        // A path that is not found is still no file at all.
        let absent = d.0.join("absent.json");
        assert_eq!(read_head_backend(&[absent]), HeadBackendReading::NoFile);
    }

    #[test]
    fn not_opened_is_a_cannot_tell_that_is_neither_unreadable_nor_no_answer() {
        let n = HeadBackendReading::NotOpened {
            file: PathBuf::from("/x/hb.json"),
            why: "Not a directory (os error 20)".to_owned(),
        };
        assert!(!n.head_is_not_the_vendor_board());
        assert_eq!(n.rank(), 2);
        let u = HeadBackendReading::Unreadable {
            file: PathBuf::from("/x/hb.json"),
            why: "Not a directory (os error 20)".to_owned(),
        };
        let none = HeadBackendReading::NoAnswer {
            places: vec![PathBuf::from("/x/hb.json")],
            why: "reading it did not finish within 250 ms".to_owned(),
        };
        assert_ne!(n, u);
        assert_ne!(n, none);
        assert_eq!(n.rank(), u.rank());
        assert_eq!(n.rank(), none.rank());
    }

    #[test]
    fn a_lone_surrogate_escape_is_not_called_invalid_json() {
        // Item 7: the server reads these documents (pwsh 7.4.14: a plc-sim document with
        // "\ud800" in link resolves to plc-sim), so "not valid JSON" would be false. The
        // console still does not read them, and says so.
        for escape in [r"\ud800", r"\udc00", r"\ud800x", r"\ud800\u0041"] {
            let t = format!(
                r#"{{"schema":1,"head":{{"backend":"plc-sim"}},"link":{{"x":"{escape}"}}}}"#
            );
            let e = classify_head_backend_text(&t).unwrap_err();
            assert!(e.contains("half of a surrogate pair"), "{escape}: {e}");
            assert!(e.contains("this console does not read"), "{escape}: {e}");
            assert!(!e.contains("not valid JSON"), "{escape}: {e}");
            // The parser's own words stay in the reason, for whoever reads the log.
            assert!(e.contains("hex escape at line 1 column"), "{escape}: {e}");
        }
        // A proper pair is a character and reads as before.
        let pair = r#"{"schema":1,"head":{"backend":"plc-sim"},"link":{"x":"\ud83d\ude00"}}"#;
        assert_eq!(classify_head_backend_text(pair), Ok(NamedBackend::Plc("plc-sim".to_owned())));
        // The parser texts that this match relies on are pinned by the cases above; an
        // escape that is merely broken is still "not valid JSON".
        for broken in [r#"\u12"#, r#"\uZZZZ"#] {
            let t = format!(r#"{{"head":{{"backend":"plc-sim"}},"x":"{broken}"}}"#);
            let e = classify_head_backend_text(&t).unwrap_err();
            assert!(e.contains("not valid JSON"), "{broken}: {e}");
            assert!(!e.contains("surrogate"), "{broken}: {e}");
        }
    }

    #[test]
    fn nesting_is_read_to_127_levels_and_refused_from_128_and_the_reason_says_so() {
        // Item 7: serde_json's recursion limit, left at its default. 127 levels (the
        // top-level object counted as 1) read; 128 do not, while the server and
        // camera_service.py read much deeper. A change of the parser's limit, either way,
        // fails here and is a decision, not a drift.
        assert_eq!(
            classify_head_backend_text(&plc_document_nested_to(NESTING_REFUSED_FROM - 1)),
            Ok(NamedBackend::Plc("plc-sim".to_owned()))
        );
        for levels in [NESTING_REFUSED_FROM, NESTING_REFUSED_FROM + 1, 1000] {
            let e = classify_head_backend_text(&plc_document_nested_to(levels)).unwrap_err();
            assert!(e.contains("nests 128 levels deep or more"), "{levels}: {e}");
            assert!(e.contains("this console does not read"), "{levels}: {e}");
            assert!(e.contains("recursion limit exceeded"), "{levels}: {e}");
            assert!(!e.contains("not valid JSON"), "{levels}: {e}");
        }
        assert_eq!(NESTING_REFUSED_FROM, 128, "the reason's number is the parser's limit");
    }

    #[test]
    fn a_file_of_tens_of_thousands_of_opening_brackets_is_refused_without_overflowing_the_stack() {
        // Why the recursion limit is not lifted: the file may be 64 KiB, which is room for
        // 65,536 levels. The read runs on a thread of its own in the console, and a parser
        // that recursed that deep would take the stack with it; this one stops at 128.
        let d = Scratch::new("deep");
        let cap = usize::try_from(MAX_BACKEND_FILE_BYTES).unwrap();
        let mut body = br#"{"head":{"backend":"plc-sim"},"link":"#.to_vec();
        body.resize(cap, b'[');
        let f = d.file("deep.json", &body);
        let job = f.clone();
        let r =
            PendingHeadBackendRead::start(vec![f.clone()], Duration::from_secs(20), move || {
                read_head_backend(&[job])
            })
            .wait();
        match r {
            HeadBackendReading::Unreadable { file, why } => {
                assert_eq!(file, f);
                assert!(why.contains("nests 128 levels deep or more"), "{why}");
            }
            other => panic!("expected Unreadable, got {other:?}"),
        }
    }

    #[test]
    fn the_read_deadline_is_long_enough_for_a_cold_local_read() {
        // Re-review of the second fix chain, item 10: the other half of the bound. A deadline
        // of a few milliseconds keeps every test that only checks the ceiling green, and then
        // a cold first read (a virus scan on the first open, a thread start on a busy PC)
        // misses it. With a `plc-*` head-backend.json that read is NoAnswer, and the console
        // sends the head 106r to the address that is no longer the head and says "BOTH
        // boards". 100 ms is a floor of a few hundred times a warm local read, not a
        // measurement of a cold one.
        assert!(
            READ_DEADLINE >= Duration::from_millis(100),
            "{READ_DEADLINE:?} is too short for a cold first read"
        );
    }

    #[test]
    fn a_local_file_read_finishes_well_inside_the_deadline() {
        // Item 10, the optional half: the floor above is only a floor if a local read is far
        // inside it. Twenty rounds, each starting its own thread as the console's STOP does;
        // the best round must be a real reading, in under a quarter of the deadline. The
        // best of twenty is used so that a busy test machine, which slows some rounds,
        // cannot fail it; a deadline that even the best round misses is too short.
        let d = Scratch::new("coldlocal");
        let f = d.file("hb.json", text("plc-sim").as_bytes());
        let mut best: Option<Duration> = None;
        for _ in 0..20 {
            let job = f.clone();
            let t0 = Instant::now();
            let r = PendingHeadBackendRead::start(vec![f.clone()], READ_DEADLINE, move || {
                read_head_backend(&[job])
            })
            .wait();
            let took = t0.elapsed();
            if r.head_is_not_the_vendor_board() {
                best = Some(best.map_or(took, |b| b.min(took)));
            }
        }
        let best = best.expect("not one of twenty rounds read the file inside the deadline");
        assert!(best < READ_DEADLINE / 4, "best of twenty took {best:?} against {READ_DEADLINE:?}");
    }
}
