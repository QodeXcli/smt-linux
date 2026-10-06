//! The stand-in on every host that is not 64-bit Windows.
//!
//! The vendor library is a Windows DLL. So on Linux — which is where this workspace's CI
//! runs — there is nothing to link against.
//!
//! The answer is not a `cfg` that deletes the type, because then `smt-app` would need its
//! own `cfg` at every call site and the Linux build would stop type-checking the live
//! path. Instead the type exists everywhere and is **uninhabited** here: it cannot be
//! constructed, [`ZmcLiveConsole::open`] says so in words an operator can act on, and the
//! [`ZmcConsole`] impl is reachable only from a value that cannot exist.
//!
//! ✓ The dry run (`smt zmc-dry-run`) is unaffected and is the default on every platform.

use core::convert::Infallible;
use core::time::Duration;

use smt_link::zmc::{ZmcCommand, ZmcConsole, ZmcConsoleError};

use crate::error::ZmcLinkError;

/// A connected `ZMC` controller — on a host where one cannot be connected to.
#[derive(Debug)]
pub struct ZmcLiveConsole(Infallible);

impl ZmcLiveConsole {
    /// The reply timeout this project uses unless told otherwise.
    pub const DEFAULT_TIMEOUT: Duration = Duration::from_millis(2000);

    /// The pause between `IDLE` polls while waiting for a move to finish.
    pub const DEFAULT_SETTLE: Duration = Duration::from_millis(2);

    /// Always refuses on this platform.
    ///
    /// # Errors
    /// Always [`ZmcLinkError::NotSupportedOnThisPlatform`].
    pub fn open(
        _address: &str,
        _timeout: Duration,
        _settle: Duration,
    ) -> Result<Self, ZmcLinkError> {
        Err(ZmcLinkError::NotSupportedOnThisPlatform {
            needed: "a 64-bit Windows host with zmotion.dll beside the binary",
        })
    }

    /// Which controller this console is connected to.
    pub fn address(&self) -> &str {
        match self.0 {}
    }

    /// Send one already-rendered ZBasic command string.
    ///
    /// # Errors
    /// Unreachable: this type cannot be constructed on this platform.
    pub fn send_raw(&mut self, _command: &str) -> Result<String, ZmcConsoleError> {
        match self.0 {}
    }
}

impl ZmcConsole for ZmcLiveConsole {
    fn execute(&mut self, _command: &ZmcCommand) -> Result<String, ZmcConsoleError> {
        match self.0 {}
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn opening_a_controller_from_a_non_windows_host_refuses_and_names_what_is_missing() {
        let err = ZmcLiveConsole::open("192.168.0.11", Duration::from_secs(2), Duration::ZERO)
            .expect_err("no ZMC can be opened from here");
        let shown = err.to_string();
        assert!(shown.contains("64-bit Windows"), "{shown}");
        assert!(shown.contains("dry run"), "the refusal must say what still works: {shown}");
    }
}
