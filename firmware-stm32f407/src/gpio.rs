//! Raw GPIO helpers, one match arm per port.
//!
//! The PAC gives each GPIO port its own register-block *type*, so a reference to a
//! register cannot be returned from a `match` (the arms would have incompatible types).
//! Every helper therefore performs the whole register operation inside each arm, via a
//! macro so the ports stay a single list.
//!
//! All functions are safe wrappers: the raw MMIO is contained here, and BSRR/IDR/MODER
//! accesses affect only the addressed pin (BSRR) or have no side effects (IDR read).
//!
//! # ⚠ Every helper must cover every port this board uses
//!
//! An unhandled port is a **silent no-op**, and that is the dangerous failure mode here:
//! the disassembled legacy firmware reads its limit and home inputs on **PF0-3/5-7, PB8,
//! PC13/14, PE4, PG10** (`docs/FIRMWARE-FINDINGS.md`), so a helper that stopped at
//! GPIOE — as these did — would leave the limit pins unconfigured and read them as `0`.
//! With the correct active-LOW polarity that reads as *triggered*, which fails safe; with
//! the wrong one it reads as *clear*, which does not. All four helpers now cover A..I,
//! which is every port the STM32F407ZET6 has. [`port_is_supported`] exists so a caller
//! can check a configured port at compile time rather than discovering the no-op on the
//! bench.

use stm32f4xx_hal::pac;

/// Pull-up/pull-down configuration for an input pin (PUPDR encoding).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Pull {
    /// No internal pull. Correct for an input already pulled by external hardware — the
    /// preferred wiring for the vacuum switch next to the servo drives, where an external
    /// 4.7-10 kΩ beats the internal ~40 kΩ for noise immunity.
    ///
    /// Not currently used by [`crate::board`], which pulls every input internally so that
    /// a board with no external pulls still reads defined levels. Keep the variant: the
    /// choice belongs to whoever wires the board, and silently having no way to express
    /// "already pulled externally" would invite fighting pull-ups.
    #[allow(dead_code)]
    Floating,
    /// Internal pull-up (~40 kΩ). Required for an NPN open-collector sensor with no
    /// external pull-up, and for a normally-open switch to ground.
    Up,
    /// Internal pull-down (~40 kΩ).
    Down,
}

impl Pull {
    const fn pupdr_bits(self) -> u32 {
        match self {
            Pull::Floating => 0b00,
            Pull::Up => 0b01,
            Pull::Down => 0b10,
        }
    }
}

/// Whether a port letter is one this module actually drives.
///
/// Use it in a `const` assertion next to any configured pin, so an unsupported port is a
/// build error rather than a helper that quietly does nothing.
#[must_use]
pub const fn port_is_supported(port: char) -> bool {
    matches!(port, 'A'..='I')
}

/// Expand `$body` once per GPIO port, binding `$gpio` to that port's PAC type.
macro_rules! for_port {
    ($port:expr, $default:expr, $gpio:ident => $body:expr) => {
        match $port {
            'A' => {
                use pac::GPIOA as $gpio;
                $body
            }
            'B' => {
                use pac::GPIOB as $gpio;
                $body
            }
            'C' => {
                use pac::GPIOC as $gpio;
                $body
            }
            'D' => {
                use pac::GPIOD as $gpio;
                $body
            }
            'E' => {
                use pac::GPIOE as $gpio;
                $body
            }
            'F' => {
                use pac::GPIOF as $gpio;
                $body
            }
            'G' => {
                use pac::GPIOG as $gpio;
                $body
            }
            'H' => {
                use pac::GPIOH as $gpio;
                $body
            }
            'I' => {
                use pac::GPIOI as $gpio;
                $body
            }
            _ => $default,
        }
    };
}

/// Set an output pin high or low via the port's BSRR (atomic, single-pin).
pub fn write_pin(port: char, pin: u8, high: bool) {
    let bit = u32::from(pin & 0x0F);
    let bits = if high { 1u32 << bit } else { 1u32 << (bit + 16) };
    // SAFETY: single atomic write to a GPIO BSRR; affects only the addressed pin.
    for_port!(port, (), G => unsafe { (*G::ptr()).bsrr().write(|w| w.bits(bits)) })
}

/// Read an input pin from the port's IDR.
#[must_use]
pub fn read_pin(port: char, pin: u8) -> bool {
    let shift = u32::from(pin & 0x0F);
    // SAFETY: raw IDR read, no side effects.
    for_port!(port, false, G => (unsafe { (*G::ptr()).idr().read().bits() } >> shift) & 1 == 1)
}

/// Configure a pin as a push-pull output (MODER=01, OTYPER=0). Clock must be enabled.
pub fn configure_output(port: char, pin: u8) {
    let p = u32::from(pin & 0x0F);
    // SAFETY: read-modify-write of MODER/OTYPER for one pin.
    for_port!(port, (), G => unsafe {
        let g = &*G::ptr();
        g.moder().modify(|r, w| w.bits((r.bits() & !(0b11 << (p * 2))) | (0b01 << (p * 2))));
        g.otyper().modify(|r, w| w.bits(r.bits() & !(1 << p)));
    })
}

/// Configure a pin as an input (MODER=00) with the given internal pull. Clock must be
/// enabled.
///
/// ⚠ Passing [`Pull::Floating`] to a pin with no external pull leaves it undefined: it
/// will read as noise, not as a stable level. Every input this firmware configures must
/// be pulled either here or on the board, and the two must not fight each other.
pub fn configure_input(port: char, pin: u8, pull: Pull) {
    let p = u32::from(pin & 0x0F);
    let pull_bits = pull.pupdr_bits();
    // SAFETY: read-modify-write of MODER/PUPDR for one pin.
    for_port!(port, (), G => unsafe {
        let g = &*G::ptr();
        g.moder().modify(|r, w| w.bits(r.bits() & !(0b11 << (p * 2))));
        g.pupdr().modify(|r, w| w.bits((r.bits() & !(0b11 << (p * 2))) | (pull_bits << (p * 2))));
    })
}

/// Configure a pin for an alternate function: MODER=10, and the AF number written to the
/// low or high AFR half depending on the pin. Clock must be enabled.
pub fn configure_alternate(port: char, pin: u8, af: u8) {
    let p = u32::from(pin & 0x0F);
    let af = u32::from(af & 0x0F);
    // SAFETY: read-modify-write of MODER/AFR for one pin.
    for_port!(port, (), G => unsafe {
        let g = &*G::ptr();
        g.moder().modify(|r, w| w.bits((r.bits() & !(0b11 << (p * 2))) | (0b10 << (p * 2))));
        if p < 8 {
            let s = p * 4;
            g.afrl().modify(|r, w| w.bits((r.bits() & !(0xF << s)) | (af << s)));
        } else {
            let s = (p - 8) * 4;
            g.afrh().modify(|r, w| w.bits((r.bits() & !(0xF << s)) | (af << s)));
        }
    })
}
