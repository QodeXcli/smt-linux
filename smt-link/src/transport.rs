//! The byte transport: the seam between link logic and the physical RS-232 port.
//!
//! Everything the link does is expressed against [`ByteTransport`], a non-blocking
//! read/write of raw bytes. That is the whole reason the link is testable without
//! hardware: the real port and a mock both implement it, and the link cannot tell them
//! apart.
//!
//! # ⚠ Safety-relevant
//!
//! Every stop command this software issues travels out through this transport, and the
//! only stop that does not is the E-stop, which needs a person (see
//! `smt_contract::safety_state`). A `write` that silently fails or blocks is therefore a
//! stop that did not happen. Implementations must be non-blocking
//! and must report short writes honestly; the link treats a short write as a fault, not
//! a retry-and-hope.
//!
//! The real adapter (target host only) is a dozen lines wrapping the `serialport` crate:
//! `write` → `port.write`, `read` → a non-blocking `port.read` with a zero timeout
//! mapped to `Ok(0)`. It is deliberately not in this crate, so the workspace builds and
//! tests with no hardware dependency.

/// Why a transport operation failed.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TransportError {
    /// The port is closed or disconnected.
    Disconnected,
    /// A lower-level I/O error, described.
    Io(String),
}

/// A non-blocking bidirectional byte stream.
pub trait ByteTransport {
    /// Write bytes, returning how many were accepted. A short write (fewer than
    /// `bytes.len()`) is surfaced to the caller, never hidden.
    ///
    /// # Errors
    /// [`TransportError`] if the port is gone or errored.
    fn write(&mut self, bytes: &[u8]) -> Result<usize, TransportError>;

    /// Read up to `buf.len()` bytes without blocking. `Ok(0)` means "no data right now",
    /// which is normal and not an error.
    ///
    /// # Errors
    /// [`TransportError`] if the port is gone or errored.
    fn read(&mut self, buf: &mut [u8]) -> Result<usize, TransportError>;
}

/// An in-memory loopback: whatever is written can be read back. Models nothing real,
/// but is the simplest way to exercise the encode→decode round trip end to end.
#[derive(Debug, Default)]
pub struct LoopbackTransport {
    buffer: std::collections::VecDeque<u8>,
    connected: bool,
}

impl LoopbackTransport {
    /// A connected loopback.
    #[must_use]
    pub fn new() -> Self {
        LoopbackTransport { buffer: std::collections::VecDeque::new(), connected: true }
    }

    /// Simulate the port disconnecting.
    pub fn disconnect(&mut self) {
        self.connected = false;
    }
}

impl ByteTransport for LoopbackTransport {
    fn write(&mut self, bytes: &[u8]) -> Result<usize, TransportError> {
        if !self.connected {
            return Err(TransportError::Disconnected);
        }
        self.buffer.extend(bytes.iter().copied());
        Ok(bytes.len())
    }

    fn read(&mut self, buf: &mut [u8]) -> Result<usize, TransportError> {
        if !self.connected {
            return Err(TransportError::Disconnected);
        }
        let mut n = 0;
        for slot in buf.iter_mut() {
            match self.buffer.pop_front() {
                Some(b) => {
                    *slot = b;
                    n += 1;
                }
                None => break,
            }
        }
        Ok(n)
    }
}

/// A transport whose reads come from a pre-loaded script, independent of what is
/// written. Models an MCU that replies with fixed bytes — the way a captured session is
/// replayed back at the link. Writes are recorded for assertions.
#[derive(Debug, Default)]
pub struct ScriptedTransport {
    to_read: std::collections::VecDeque<u8>,
    /// Every byte written to the transport, for test assertions.
    pub written: Vec<u8>,
    connected: bool,
}

impl ScriptedTransport {
    /// A scripted transport that will hand out `response_bytes` on reads.
    #[must_use]
    pub fn new(response_bytes: impl IntoIterator<Item = u8>) -> Self {
        ScriptedTransport {
            to_read: response_bytes.into_iter().collect(),
            written: Vec::new(),
            connected: true,
        }
    }

    /// Queue more bytes to be read later (e.g. a reply that arrives after a request).
    pub fn push_response(&mut self, bytes: &[u8]) {
        self.to_read.extend(bytes.iter().copied());
    }

    /// Drop the connection.
    pub fn disconnect(&mut self) {
        self.connected = false;
    }
}

impl ByteTransport for ScriptedTransport {
    fn write(&mut self, bytes: &[u8]) -> Result<usize, TransportError> {
        if !self.connected {
            return Err(TransportError::Disconnected);
        }
        self.written.extend_from_slice(bytes);
        Ok(bytes.len())
    }

    fn read(&mut self, buf: &mut [u8]) -> Result<usize, TransportError> {
        if !self.connected {
            return Err(TransportError::Disconnected);
        }
        let mut n = 0;
        for slot in buf.iter_mut() {
            match self.to_read.pop_front() {
                Some(b) => {
                    *slot = b;
                    n += 1;
                }
                None => break,
            }
        }
        Ok(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn loopback_reads_back_what_was_written() {
        let mut t = LoopbackTransport::new();
        assert_eq!(t.write(&[1, 2, 3]), Ok(3));
        let mut buf = [0u8; 8];
        assert_eq!(t.read(&mut buf), Ok(3));
        assert_eq!(&buf[..3], &[1, 2, 3]);
        assert_eq!(t.read(&mut buf), Ok(0), "no data left is Ok(0), not an error");
    }

    #[test]
    fn a_disconnected_transport_errors_rather_than_pretending() {
        let mut t = LoopbackTransport::new();
        t.disconnect();
        assert_eq!(t.write(&[1]), Err(TransportError::Disconnected));
        assert_eq!(t.read(&mut [0u8; 1]), Err(TransportError::Disconnected));
    }

    #[test]
    fn scripted_transport_records_writes_and_replays_reads() {
        let mut t = ScriptedTransport::new([0xAA, 0x55]);
        t.write(&[0x10, 0x01]).expect("writes");
        assert_eq!(t.written, vec![0x10, 0x01]);
        let mut buf = [0u8; 4];
        assert_eq!(t.read(&mut buf), Ok(2));
        assert_eq!(&buf[..2], &[0xAA, 0x55]);
    }
}
