//! The real [`ZmcConsole`]: one ZBasic command string out, one reply back.
//!
//! ## ⚠⚠ Safety — this is the live motion path, so the residuals are restated
//!
//! Single-channel safety wiring, no external device monitoring, no guard interlock, and
//! **the E-stop needs a person** — nothing stops this machine automatically except
//! software that may itself have failed. `SafetyResidual::AS_BUILT` is unchanged by this
//! file, which adds a way to *send* motion and no way to make it safer.
//!
//! Three more, specific to this crate:
//!
//! - ⚠ A non-zero return from `ZMC_DirectCommand` becomes
//!   [`ZmcConsoleError::LinkFailed`], whose documented meaning is **"the command may or
//!   may not have run"**. For a move that means the axis position is *unknown*, not
//!   unchanged. Nothing here converts a failed send into "it did not move".
//! - ⚠ The gantry's stop goes out over this same socket. A stop that cannot be sent is
//!   recorded as unknown by [`smt_link::stop`] and the operator is told to use the
//!   E-stop; this crate does not pretend a timeout stopped anything.
//! - ⚠⚠ Opening this console does **not** permit live motion.
//!   `smt_link::zmc::gantry::LivePermit` is the gate, it reports every unmet
//!   precondition, and it has no `force`. A console is a socket, not an authorisation.

use core::ffi::{c_char, CStr};
use std::ffi::CString;
use std::time::Duration;

use smt_link::zmc::{ZmcCommand, ZmcConsole, ZmcConsoleError};

use crate::error::{describe_code, ZmcLinkError};
use crate::raw::{ZMC_Close, ZMC_DirectCommand, ZMC_OpenEth, ZMC_SetTimeOut, ZmcHandle};

/// How many bytes of reply this console will accept.
///
/// Every reply this project reads is one number or an error line. The vendor's own
/// examples use buffers of this order, and a reply that overflows it comes back as a
/// vendor error (`20100`, "reply buffer too short") rather than as truncated text.
const REPLY_BYTES: usize = 2048;

/// A connected `ZMC` controller.
///
/// Created by [`ZmcLiveConsole::open`], closed on drop. It implements exactly one thing:
/// [`ZmcConsole`], the single-method trait the whole of `smt_link::zmc` is written
/// against, so the gantry code that drove the simulator drives this with no change.
#[derive(Debug)]
pub struct ZmcLiveConsole {
    handle: ZmcHandle,
    address: String,
    reply: Vec<c_char>,
    settle: Duration,
}

// The handle is used only through `&mut self`, and the library's own documentation treats
// one handle as one connection owned by one caller. It is deliberately NOT `Sync`: two
// threads commanding one gantry is not a thing this project wants to be expressible.
unsafe impl Send for ZmcLiveConsole {}

impl ZmcLiveConsole {
    /// The reply timeout this project uses unless told otherwise.
    ///
    /// ⚠ A number chosen to be comfortably longer than a LAN round trip and far shorter
    /// than a person's patience, **not** measured on this machine. The achievable
    /// host↔controller rate is still a measurement this project owes itself (`CLAUDE.md`,
    /// *Adaptations*: "Measure actual achievable host↔MCU round-trip rate; don't assume a
    /// number").
    pub const DEFAULT_TIMEOUT: Duration = Duration::from_millis(2000);

    /// The pause between `IDLE` polls while waiting for a move to finish.
    ///
    /// A poll loop with no pause floods the controller's command socket, which is the one
    /// socket a stop also has to travel over.
    pub const DEFAULT_SETTLE: Duration = Duration::from_millis(2);

    /// Open an Ethernet connection to the controller at `address`.
    ///
    /// # Errors
    /// [`ZmcLinkError::AddressNotCString`] if the address cannot be passed to C,
    /// [`ZmcLinkError::OpenFailed`] if the controller refuses or is unreachable, and
    /// [`ZmcLinkError::TimeoutRejected`] if the reply timeout is not accepted.
    pub fn open(address: &str, timeout: Duration, settle: Duration) -> Result<Self, ZmcLinkError> {
        let c_address = CString::new(address)
            .map_err(|_| ZmcLinkError::AddressNotCString { address: address.to_string() })?;

        let mut handle: ZmcHandle = core::ptr::null_mut();
        // SAFETY: `c_address` is a live NUL-terminated string for the duration of the
        // call, and `handle` is a live, writable `ZmcHandle`. On a non-zero return the
        // library has not produced a handle, which is why it is checked before use.
        let code = unsafe { ZMC_OpenEth(c_address.as_ptr(), &mut handle as *mut ZmcHandle) };
        if code != 0 || handle.is_null() {
            return Err(ZmcLinkError::OpenFailed {
                address: address.to_string(),
                code,
                meaning: describe_code(code),
            });
        }

        let console =
            Self { handle, address: address.to_string(), reply: vec![0; REPLY_BYTES], settle };

        let ms = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX);
        // SAFETY: `handle` is non-null and was produced by `ZMC_OpenEth` above. On an
        // error return the handle is still ours and is closed by `console`'s `Drop`.
        let code = unsafe { ZMC_SetTimeOut(console.handle, ms) };
        if code != 0 {
            return Err(ZmcLinkError::TimeoutRejected { code, meaning: describe_code(code) });
        }

        Ok(console)
    }

    /// Which controller this console is connected to.
    pub fn address(&self) -> &str {
        &self.address
    }

    /// Send one already-rendered ZBasic command string.
    ///
    /// Public because the ordered commissioning list in `docs/zmc-motion.md` is a
    /// sequence of strings to be diffed against `ZDevelop`'s terminal, and being able to
    /// send one by hand is how that diff gets done.
    ///
    /// # Errors
    /// [`ZmcConsoleError::Refused`] if the string cannot be passed to C, and
    /// [`ZmcConsoleError::LinkFailed`] — **meaning the command may or may not have run** —
    /// on any non-zero vendor return.
    pub fn send_raw(&mut self, command: &str) -> Result<String, ZmcConsoleError> {
        let c_command = CString::new(command).map_err(|_| ZmcConsoleError::Refused {
            sent: command.to_string(),
            reason: "the command contains a NUL byte and cannot be passed to the library",
        })?;

        self.reply.fill(0);
        let len = u32::try_from(self.reply.len()).unwrap_or(u32::MAX);
        // SAFETY: `handle` is non-null for this console's whole lifetime (checked at
        // `open`, closed only in `Drop`); `c_command` is a live NUL-terminated string for
        // the duration of the call; `self.reply` is a live, writable buffer of exactly
        // `len` bytes, which is the length handed to the library.
        let code = unsafe {
            ZMC_DirectCommand(self.handle, c_command.as_ptr(), self.reply.as_mut_ptr(), len)
        };

        if code != 0 {
            return Err(ZmcConsoleError::LinkFailed {
                detail: format!(
                    "{} returned {code} for `{command}` ({})",
                    self.address,
                    describe_code(code)
                ),
            });
        }

        // SAFETY: the library NUL-terminates within the `len` bytes it was given, and the
        // buffer was zeroed before the call, so a terminator exists either way.
        let reply = unsafe { CStr::from_ptr(self.reply.as_ptr()) };
        Ok(reply.to_string_lossy().trim().to_string())
    }
}

impl ZmcConsole for ZmcLiveConsole {
    fn execute(&mut self, command: &ZmcCommand) -> Result<String, ZmcConsoleError> {
        self.send_raw(&command.render())
    }

    fn settle(&mut self) {
        std::thread::sleep(self.settle);
    }
}

impl Drop for ZmcLiveConsole {
    fn drop(&mut self) {
        if !self.handle.is_null() {
            // SAFETY: the handle came from `ZMC_OpenEth`, has not been closed (this is
            // the only `ZMC_Close` call site and `Drop` runs once), and is nulled after
            // so nothing can reach it again. A failure to close is not actionable here —
            // the process is releasing the socket either way.
            let _ = unsafe { ZMC_Close(self.handle) };
            self.handle = core::ptr::null_mut();
        }
    }
}
