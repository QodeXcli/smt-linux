//! Board wiring — **fill these in from your schematic before flashing.**
//!
//! Nothing in this file can be inferred from the reverse-engineering report: it names
//! TIM1/TIM8 for step generation but not which GPIO pins carry step/dir, the limit
//! switches, the vacuum ADC channel, or the valve relays. Every constant here is a
//! placeholder marked with what it must become. A wrong pin here is a wrong wire in
//! software — on a machine with no hardware E-stop, verify each against the board.

/// UART used to talk to the host (the RS-232 link). USART2 on PA2 (TX) / PA3 (RX) is a
/// common default on STM32F4 boards; change to match the transceiver wiring.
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

/// Vacuum-pressure ADC: which ADC channel the sensor is on. **Placeholder.**
pub const VACUUM_ADC_CHANNEL: u8 = 0;

/// Per-axis wiring, indexed as `smt_firmware::hal::axis_index` (X, Y, Z, R).
/// **All placeholders — set from schematic.** Ports are 'A'..'I'.
pub mod axis_pins {
    /// Limit-switch input pins per axis: (port, pin).
    pub const LIMIT: [(char, u8); 4] = [('C', 0), ('C', 1), ('C', 2), ('C', 3)];
}

/// Valve relay outputs: (port, pin) for [vacuum-pick, purge-blow]. **Placeholders.**
pub const VALVE_PINS: [(char, u8); 2] = [('D', 0), ('D', 1)];
