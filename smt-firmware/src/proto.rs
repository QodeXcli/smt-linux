//! The new host↔firmware command set.
//!
//! Both firmware and host are being rewritten in Rust, so this protocol is **ours to
//! define** — unlike the legacy protocol (`smt-protocol`), whose payload layouts are
//! reverse-engineered unknowns. We reuse the legacy *frame envelope* and codec (proven,
//! `no_std`, same `0xAA55 … 0x0D0A` framing so a logic analyser sees a familiar shape),
//! but the payloads below have explicit, documented little-endian layouts with no
//! ambiguity.
//!
//! Keeping the framing identical also means a single capture tool and a single decoder
//! serve both the legacy machine (during migration) and the new firmware (in service).

use crate::hal::AXES;
use crate::trajectory::Checkpoint;
use smt_protocol::opcode::CommandId;

/// New-protocol command IDs. Chosen above the legacy range (0x01–0x40) so a mixed
/// capture is unambiguous about which firmware produced a frame.
pub mod cmd {
    use super::CommandId;
    /// Stream one trajectory checkpoint. Payload: `tick:u64_le, x:i32_le, y, z, r`.
    pub const STREAM_CHECKPOINT: CommandId = CommandId(0x50);
    /// Commanded stop. No payload. Requests the firmware bring motion to a controlled
    /// halt and hold.
    pub const STOP: CommandId = CommandId(0x51);
    /// Query status. Firmware replies; the reply layout is firmware-owned.
    pub const GET_STATUS: CommandId = CommandId(0x01);
}

/// Byte length of a [`cmd::STREAM_CHECKPOINT`] payload: `u64` tick + four `i32` steps.
pub const CHECKPOINT_PAYLOAD_LEN: usize = 8 + 4 * AXES;

/// Why a checkpoint payload would not decode.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ChdecodeError {
    /// The payload was not exactly [`CHECKPOINT_PAYLOAD_LEN`] bytes.
    WrongLength {
        /// The length received.
        got: usize,
    },
}

/// Decode a checkpoint payload (little-endian), the firmware-defined layout.
///
/// # Errors
/// [`ChdecodeError::WrongLength`] if the payload is not exactly the fixed size.
pub fn decode_checkpoint(payload: &[u8]) -> Result<Checkpoint, ChdecodeError> {
    if payload.len() != CHECKPOINT_PAYLOAD_LEN {
        return Err(ChdecodeError::WrongLength { got: payload.len() });
    }
    let mut tick_bytes = [0u8; 8];
    tick_bytes.copy_from_slice(payload.get(0..8).unwrap_or(&[0; 8]));
    let at_tick = u64::from_le_bytes(tick_bytes);

    let mut steps = [0i32; AXES];
    for (i, slot) in steps.iter_mut().enumerate() {
        let base = 8 + i * 4;
        let mut b = [0u8; 4];
        b.copy_from_slice(payload.get(base..base + 4).unwrap_or(&[0; 4]));
        *slot = i32::from_le_bytes(b);
    }
    Ok(Checkpoint { at_tick, steps })
}

/// Encode a checkpoint payload into `out`, returning the bytes written. The host side
/// uses this; kept here so both ends share one layout definition.
///
/// # Panics
/// Never — `out` must be at least [`CHECKPOINT_PAYLOAD_LEN`]; a shorter slice writes
/// nothing and returns 0.
#[must_use]
pub fn encode_checkpoint(cp: &Checkpoint, out: &mut [u8]) -> usize {
    if out.len() < CHECKPOINT_PAYLOAD_LEN {
        return 0;
    }
    let mut n = 0;
    for b in cp.at_tick.to_le_bytes() {
        if let Some(slot) = out.get_mut(n) {
            *slot = b;
            n += 1;
        }
    }
    for step in cp.steps {
        for b in step.to_le_bytes() {
            if let Some(slot) = out.get_mut(n) {
                *slot = b;
                n += 1;
            }
        }
    }
    n
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_checkpoint_round_trips_through_its_payload() {
        let cp = Checkpoint { at_tick: 0x0102_0304_0506_0708, steps: [-5, 10, i32::MIN, 42] };
        let mut buf = [0u8; CHECKPOINT_PAYLOAD_LEN];
        let n = encode_checkpoint(&cp, &mut buf);
        assert_eq!(n, CHECKPOINT_PAYLOAD_LEN);
        assert_eq!(decode_checkpoint(&buf), Ok(cp));
    }

    #[test]
    fn a_wrong_length_payload_is_refused() {
        assert_eq!(decode_checkpoint(&[0u8; 8]), Err(ChdecodeError::WrongLength { got: 8 }));
    }

    #[test]
    fn the_payload_is_little_endian_as_documented() {
        let cp = Checkpoint { at_tick: 1, steps: [1, 0, 0, 0] };
        let mut buf = [0u8; CHECKPOINT_PAYLOAD_LEN];
        let _ = encode_checkpoint(&cp, &mut buf);
        assert_eq!(buf[0], 1, "tick low byte first");
        assert_eq!(buf[8], 1, "x low byte first");
    }
}
