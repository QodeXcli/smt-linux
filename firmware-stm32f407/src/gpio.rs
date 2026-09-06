//! Raw GPIO helpers, one match arm per port.
//!
//! The PAC gives each GPIO port its own register-block *type*, so a reference to a
//! register cannot be returned from a `match` (the arms would have incompatible types).
//! Every helper therefore performs the whole register operation inside each arm, via a
//! macro so the ports stay a single list.
//!
//! All functions are safe wrappers: the raw MMIO is contained here, and BSRR/IDR/MODER
//! accesses affect only the addressed pin (BSRR) or have no side effects (IDR read).

use stm32f4xx_hal::pac;

/// Set an output pin high or low via the port's BSRR (atomic, single-pin).
pub fn write_pin(port: char, pin: u8, high: bool) {
    let bit = u32::from(pin & 0x0F);
    let bits = if high { 1u32 << bit } else { 1u32 << (bit + 16) };
    macro_rules! arm {
        ($gpio:ident) => {
            // SAFETY: single atomic write to a GPIO BSRR.
            unsafe { (*pac::$gpio::ptr()).bsrr().write(|w| w.bits(bits)) }
        };
    }
    match port {
        'A' => arm!(GPIOA),
        'B' => arm!(GPIOB),
        'C' => arm!(GPIOC),
        'D' => arm!(GPIOD),
        'E' => arm!(GPIOE),
        'F' => arm!(GPIOF),
        'G' => arm!(GPIOG),
        _ => {}
    }
}

/// Read an input pin from the port's IDR.
#[must_use]
pub fn read_pin(port: char, pin: u8) -> bool {
    let shift = u32::from(pin & 0x0F);
    macro_rules! arm {
        ($gpio:ident) => {
            // SAFETY: raw IDR read, no side effects.
            (unsafe { (*pac::$gpio::ptr()).idr().read().bits() } >> shift) & 1 == 1
        };
    }
    match port {
        'A' => arm!(GPIOA),
        'B' => arm!(GPIOB),
        'C' => arm!(GPIOC),
        'D' => arm!(GPIOD),
        'E' => arm!(GPIOE),
        'F' => arm!(GPIOF),
        'G' => arm!(GPIOG),
        _ => false,
    }
}

/// Configure a pin as a push-pull output (MODER=01, OTYPER=0). Clock must be enabled.
pub fn configure_output(port: char, pin: u8) {
    let p = u32::from(pin & 0x0F);
    macro_rules! arm {
        ($gpio:ident) => {{
            // SAFETY: read-modify-write of MODER/OTYPER for one pin.
            unsafe {
                let g = &*pac::$gpio::ptr();
                g.moder()
                    .modify(|r, w| w.bits((r.bits() & !(0b11 << (p * 2))) | (0b01 << (p * 2))));
                g.otyper().modify(|r, w| w.bits(r.bits() & !(1 << p)));
            }
        }};
    }
    match port {
        'A' => arm!(GPIOA),
        'B' => arm!(GPIOB),
        'C' => arm!(GPIOC),
        'D' => arm!(GPIOD),
        'E' => arm!(GPIOE),
        _ => {}
    }
}

/// Configure a pin as a floating input (MODER=00). Clock must be enabled.
pub fn configure_input(port: char, pin: u8) {
    let p = u32::from(pin & 0x0F);
    macro_rules! arm {
        ($gpio:ident) => {{
            // SAFETY: read-modify-write of MODER for one pin.
            unsafe {
                (*pac::$gpio::ptr()).moder().modify(|r, w| w.bits(r.bits() & !(0b11 << (p * 2))))
            }
        }};
    }
    match port {
        'A' => arm!(GPIOA),
        'B' => arm!(GPIOB),
        'C' => arm!(GPIOC),
        'D' => arm!(GPIOD),
        'E' => arm!(GPIOE),
        _ => {}
    }
}
