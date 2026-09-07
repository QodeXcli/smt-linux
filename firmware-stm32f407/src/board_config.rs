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
//! software, and nothing automatic catches it — verify each against the board.
//!
//! # ⚠ Polarity is as safety-critical as the pin number
//!
//! Every input and output here carries an explicit polarity constant, because getting one
//! backwards is not a subtle bug: an inverted limit polarity means the firmware reads
//! *clear* exactly when the axis has hit its end stop, and drives further into it. The
//! defaults follow what the legacy firmware actually does at these pins; confirm them
//! against the board anyway, because an optocoupler in the path inverts again.
//!
//! # ⚠ The E-stop is not in this file, and must not be
//!
//! The machine's E-stop is a **power-path interlock**: it removes drive power without
//! firmware participation, which is exactly what makes it worth having
//! (`docs/SAFETY-RESIDUALS.md`). The legacy controller also *reads* its state — the
//! machine stays locked out until the button is released — but **we have not identified
//! which input carries it**. So this firmware configures no E-stop input, and
//! `smt-firmware` does not claim to read one. When the pin is found, add it here as an
//! input the firmware **observes**; never put it in the stop path.

use crate::gpio::port_is_supported;

/// **Retained only until the transport rework.** The disassembled firmware shows the
/// host link is UDP over Ethernet (board `192.168.1.116`), not a UART; `USART1` exists in
/// the image but is not the PC link. These serial placeholders are kept so the current
/// (serial-modelled) link layer still builds, and must be replaced by the Ethernet/UDP
/// configuration once the protocol capture confirms the wire format —
/// see `docs/FIRMWARE-FINDINGS.md` and `docs/CAPTURE-GUIDE.md`.
pub const HOST_UART_BAUD: u32 = 115_200;

/// USART2 pins: (port, pin) for TX and RX, and the alternate function number.
///
/// AF7 is USART1/2/3 on this part. PA2/PA3 is the default USART2 pair.
/// **Placeholders — set from schematic.**
pub mod host_uart_pins {
    /// Transmit pin.
    pub const TX: (char, u8) = ('A', 2);
    /// Receive pin.
    pub const RX: (char, u8) = ('A', 3);
    /// Alternate function number (7 = USART1/2/3).
    pub const AF: u8 = 7;
}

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
    ///
    /// ⚠ The legacy firmware's limit/home inputs are on **PF, PB, PC, PE and PG** — not
    /// the PC0-3 block guessed here. Replace these from the schematic; the ports matter
    /// as much as the pins, because each port needs its clock enabled in `Board::init`.
    pub const LIMIT: [(char, u8); 4] = [('C', 0), ('C', 1), ('C', 2), ('C', 3)];

    /// Whether a limit switch reads LOW when triggered.
    ///
    /// ⚠ **`true`, and this is the safe default even before the schematic confirms it.**
    /// The disassembled legacy firmware reads its limit and home inputs as Active-LOW at
    /// the pin (`docs/FIRMWARE-FINDINGS.md`, Finding 5). With an internal pull-up, an
    /// unconnected or broken input therefore reads HIGH = *not* triggered — so confirm
    /// the wiring rather than relying on that; a severed limit wire is not detected by
    /// either polarity. An optocoupler in the path inverts this again: re-measure at the
    /// MCU pin, not at the switch.
    pub const LIMIT_ACTIVE_LOW: bool = true;

    /// The shared vacuum switch input: (port, pin). **Placeholder — set from schematic.**
    ///
    /// Sensor: **SMC ZSE30A-01-N-L**, NPN open-collector. The line reads LOW when vacuum
    /// is present, so `board.rs` inverts it. Needs a pull-up **to 3.3 V — never to the
    /// sensor's 24 V rail**, which would destroy the pin. See `Board::read_vacuum_switch`
    /// for the full wiring note.
    pub const VACUUM_SWITCH: (char, u8) = ('C', 4);

    /// Whether the vacuum switch reads LOW when vacuum is present. `true` for the fitted
    /// NPN (sinking) sensor. Set `false` only for a PNP part or an inverting opto stage.
    pub const VACUUM_ACTIVE_LOW: bool = true;
}

/// Valve relay outputs: (port, pin) for [vacuum-pick, purge-blow]. **Placeholders.**
pub const VALVE_PINS: [(char, u8); 2] = [('D', 0), ('D', 1)];

/// Whether driving a valve pin HIGH energises the valve. `false` for a sinking relay
/// board (the common case with opto-isolated relay modules). **Confirm against the
/// relay board**: getting this backwards energises both valves at reset.
pub const VALVE_ACTIVE_HIGH_ENERGISES: bool = true;

// ⚠ Compile-time checks that every configured port is one `crate::gpio` actually drives.
// An unsupported port letter makes the GPIO helpers silent no-ops — for the drive-enable
// line that means `disable_drives_hard()` does nothing at all, which is the worst
// possible failure in this firmware. These turn that into a build error.
const _: () =
    assert!(port_is_supported(drive_enable::PORT), "drive_enable::PORT must be 'A'..='I'");
const _: () = assert!(drive_enable::PIN < 16, "drive_enable::PIN must be 0..=15");
const _: () = {
    let mut i = 0;
    while i < axis_pins::LIMIT.len() {
        assert!(
            port_is_supported(axis_pins::LIMIT[i].0),
            "axis_pins::LIMIT port must be 'A'..='I'"
        );
        assert!(axis_pins::LIMIT[i].1 < 16, "axis_pins::LIMIT pin must be 0..=15");
        i += 1;
    }
    let mut i = 0;
    while i < VALVE_PINS.len() {
        assert!(port_is_supported(VALVE_PINS[i].0), "VALVE_PINS port must be 'A'..='I'");
        assert!(VALVE_PINS[i].1 < 16, "VALVE_PINS pin must be 0..=15");
        i += 1;
    }
};
const _: () = assert!(
    port_is_supported(axis_pins::VACUUM_SWITCH.0),
    "axis_pins::VACUUM_SWITCH port must be 'A'..='I'"
);
const _: () = assert!(
    port_is_supported(host_uart_pins::TX.0) && port_is_supported(host_uart_pins::RX.0),
    "host_uart_pins ports must be 'A'..='I'"
);
