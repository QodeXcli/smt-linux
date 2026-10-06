//! What a failed library call means, in words an operator can act on.

use core::fmt;

/// A failure opening, closing or using a controller handle.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ZmcLinkError {
    /// This build cannot reach a controller at all: the vendor library is a 64-bit
    /// Windows DLL and this is not a 64-bit Windows host. The rest of the workspace —
    /// the dry run included — builds and runs here unchanged.
    NotSupportedOnThisPlatform {
        /// What the binding would have needed.
        needed: &'static str,
    },
    /// `ZMC_OpenEth` refused.
    OpenFailed {
        /// The address that was tried.
        address: String,
        /// The vendor error code.
        code: i32,
        /// Its meaning, where the vendor's table gives one.
        meaning: &'static str,
    },
    /// The address could not be passed to a C function — it contained a NUL byte.
    AddressNotCString {
        /// What was given.
        address: String,
    },
    /// A command string could not be passed to a C function — it contained a NUL byte.
    /// ⚠ Nothing [`smt_link::zmc::ZmcCommand::render`] produces can do this; a command
    /// that trips this came from somewhere else.
    CommandNotCString {
        /// What was given.
        command: String,
    },
    /// `ZMC_SetTimeOut` refused.
    TimeoutRejected {
        /// The vendor error code.
        code: i32,
        /// Its meaning, where the vendor's table gives one.
        meaning: &'static str,
    },
}

impl fmt::Display for ZmcLinkError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            ZmcLinkError::NotSupportedOnThisPlatform { needed } => write!(
                f,
                "this build cannot command a ZMC: it needs {needed}. The dry run works here."
            ),
            ZmcLinkError::OpenFailed { address, code, meaning } => {
                write!(f, "could not open the ZMC at {address}: {meaning} (code {code})")
            }
            ZmcLinkError::AddressNotCString { address } => {
                write!(f, "the controller address `{address}` contains a NUL byte")
            }
            ZmcLinkError::CommandNotCString { command } => {
                write!(f, "the command `{command}` contains a NUL byte and was not sent")
            }
            ZmcLinkError::TimeoutRejected { code, meaning } => {
                write!(f, "the ZMC refused the reply timeout: {meaning} (code {code})")
            }
        }
    }
}

impl std::error::Error for ZmcLinkError {}

/// Decode a vendor error code.
///
/// ⚠ **Provenance.** This table is transcribed from `src/ZMotionSDK/ErrorCode.cs` in the
/// owner-supplied `lejoyke/ZMotionSDK` repository (2026-10-05), not from a vendor
/// document. A code the table does not carry is reported as unknown **with its number**,
/// never as a success and never as a guess.
pub const fn describe_code(code: i32) -> &'static str {
    match code {
        0 => "ok",
        2033 => "a name the controller's expression parser does not know",
        3206 => "internal call parameter error",
        20002 => "parameter error",
        20003 => "timed out",
        20006 => "operating-system error",
        20007 => "serial port failed to open",
        20008 => "network failed to open",
        20009 => "bad handle",
        20010 => "send error",
        20011 => "file error",
        20012 => "file length error",
        20013 => "file name too long",
        20014 => "file does not exist",
        20015 => "ZLB library file error",
        20016 => "file is not compiled",
        20020 => "firmware file does not match",
        20021 => "unsupported function",
        20030 => "input buffer too short",
        20100 => "reply buffer too short",
        30000 => "no reply",
        30001 => "reply error",
        30002 => "parameter error",
        30003 => "not supported",
        30004 => "file parameter error",
        30005 => "OS error",
        30006 => "single send exceeded the data limit",
        _ => "an error the vendor's published table does not list",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_code_the_table_does_not_carry_is_unknown_and_not_success() {
        assert_eq!(describe_code(0), "ok");
        assert_eq!(describe_code(20003), "timed out");
        assert!(describe_code(999_999).contains("does not list"));
    }

    #[test]
    fn every_error_says_what_to_do_about_it() {
        let e = ZmcLinkError::OpenFailed {
            address: "192.168.0.11".to_string(),
            code: 20008,
            meaning: describe_code(20008),
        };
        let shown = e.to_string();
        assert!(shown.contains("192.168.0.11"), "{shown}");
        assert!(shown.contains("network failed to open"), "{shown}");
        assert!(shown.contains("20008"), "{shown}");
    }
}
