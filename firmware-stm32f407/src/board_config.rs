//! Board wiring — **fill these in from your schematic before flashing.**
//!
//! Nothing in this file can be inferred from the reverse-engineering report — and the
//! disassembled firmware (`docs/FIRMWARE-FINDINGS.md`) shows the report was wrong on the
//! three things it did claim: step pulses are software-toggled in the TIM2/3/5/7/9/10
//! ISRs (PA0/PA3/PA4/PC2/PF9/PF10), not TIM1/TIM8 PWM; the controller reads **no** vacuum
//! ADC at all; and the host link is **UDP/Ethernet**, not RS-232. The limit/home inputs
//! are PF0-3/5-7, PB8, PC13/14, PE4, PG10, Active-LOW at the pin. Every constant here is
//! still a placeholder marked with what it must become: the firmware fixes the pin
//! *roles*, the schematic must confirm the *wiring*. A wrong pin here is a wrong wire in
//! software — on a machine whose only independent stop is a hand on the E-stop button, verify each against the board.

/// **Retained only until the transport rework.** The disassembled firmware shows the
/// host link is UDP over Ethernet (board `192.168.1.116`), not a UART; `USART1` exists in
/// the image but is not the PC link. These serial placeholders are kept so the current
/// (serial-modelled) link layer still builds, and must be replaced by the Ethernet/UDP
/// configuration once the protocol capture confirms the wire format —
/// see `docs/FIRMWARE-FINDINGS.md` and `docs/CAPTURE-GUIDE.md`.
pub const HOST_UART_BAUD: u32 = 115_200;

/// The GPIO port and pin of the **drive-enable** line, and its active level.
///
/// This is the single most safety-critical constant in the firmware: the panic handler
/// and every local stop drive this line to the disabled level via a raw register write,
/// so it must be correct even when nothing else is. Set the port letter, the pin, and
/// whether asserting the pin ENABLES the drives (active-high) or disables them.
pub mod drive_enable {
    /// Which GPIO port: 'A'..'I'. **Placeholder — set from schematic.**
    pub const PORT: char = 'E';
    /// Pin number 0..15. **Placeholder — set from schematic.**
    pub const PIN: u8 = 0;
    /// If true, a HIGH on the pin enables the drives (so disabling means driving LOW).
    /// If false, the polarity is inverted. **Confirm against the drive wiring.**
    pub const ACTIVE_HIGH_ENABLES: bool = true;
}

/// Per-axis wiring, indexed as `smt_firmware::hal::axis_index` (X, Y, Z, R).
/// **All placeholders — set from schematic.** Ports are 'A'..'I'.
pub mod axis_pins {
    /// Limit-switch input pins per axis: (port, pin).
    pub const LIMIT: [(char, u8); 4] = [('C', 0), ('C', 1), ('C', 2), ('C', 3)];

    /// The shared vacuum switch input: (port, pin). **Placeholder — set from schematic.**
    ///
    /// Sensor: **SMC ZSE30A-01-N-L**, NPN open-collector. The line reads LOW when vacuum
    /// is present, so `board.rs` inverts it. Needs a pull-up **to 3.3 V — never to the
    /// sensor's 24 V rail**, which would destroy the pin. See `Board::read_vacuum_switch`
    /// for the full wiring note.
    pub const VACUUM_SWITCH: (char, u8) = ('C', 4);
}

/// Valve relay outputs: (port, pin) for [vacuum-pick, purge-blow]. **Placeholders.**
pub const VALVE_PINS: [(char, u8); 2] = [('D', 0), ('D', 1)];
