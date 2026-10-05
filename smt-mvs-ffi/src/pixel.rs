//! `enum MvGvspPixelType`, as the 32-bit value it is — transcribed from `PixelType.h`.
//!
//! This module has no `unsafe` and no platform gate, so the one piece of the binding that
//! involves arithmetic rather than a call is tested on every host, CI included.
//!
//! ## The encoding, from `PixelType.h` lines 10–18
//!
//! ```c
//! #define MV_GVSP_PIX_MONO        0x01000000
//! #define MV_GVSP_PIX_COLOR       0x02000000
//! #define MV_GVSP_PIX_CUSTOM      0x80000000
//! #define MV_GVSP_PIX_COLOR_MASK  0xFF000000
//! #define MV_PIXEL_BIT_COUNT(n)   ((n) << 16)
//! ```
//!
//! ⚠⚠ **A "MONO" class does not mean a greyscale picture.** Every 8-bit Bayer format —
//! `BayerGR8`, `BayerRG8`, `BayerGB8`, `BayerBG8` — is built from `MV_GVSP_PIX_MONO`
//! (`PixelType.h` lines 55–58), because one Bayer pixel *is* one sample. A colour camera
//! on this machine will therefore report the MONO class, and code that branched on the
//! class to decide "is this picture colour" would get it backwards. Nothing here branches
//! on it: [`PixelFormat`] is passed through to the SDK's own encoder, which knows.
//!
//! ⚠ `PixelType_Gvsp_Undefined` is `0xFFFFFFFF` under `WIN32` and `-1` elsewhere
//! (`PixelType.h` lines 35 and 38). Same 32 bits either way, which is why this crate
//! carries the value as `u32` and never as a Rust `enum`: a C enum the SDK can widen is
//! not a closed set, and a `u32` that round-trips an unrecognised value is honest where a
//! Rust `enum` would be undefined behaviour.

/// `#define MV_GVSP_PIX_MONO 0x01000000` — `PixelType.h` line 10.
pub const MV_GVSP_PIX_MONO: u32 = 0x0100_0000;
/// `#define MV_GVSP_PIX_COLOR 0x02000000` — `PixelType.h` line 12.
pub const MV_GVSP_PIX_COLOR: u32 = 0x0200_0000;
/// `#define MV_GVSP_PIX_CUSTOM 0x80000000` — `PixelType.h`.
pub const MV_GVSP_PIX_CUSTOM: u32 = 0x8000_0000;
/// `#define MV_GVSP_PIX_COLOR_MASK 0xFF000000` — `PixelType.h`.
pub const MV_GVSP_PIX_COLOR_MASK: u32 = 0xFF00_0000;

/// Which family the format belongs to. Reported, never used to infer colour — see the
/// module note.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PixelClass {
    /// `MV_GVSP_PIX_MONO`: one sample per pixel. Greyscale **and** Bayer.
    OneSamplePerPixel,
    /// `MV_GVSP_PIX_COLOR`: interleaved colour, e.g. `RGB8_Packed`.
    Interleaved,
    /// `MV_GVSP_PIX_CUSTOM`: a vendor format, e.g. `Jpeg`.
    Custom,
    /// A class this project does not recognise.
    Unrecognised,
}

/// A GVSP pixel format, as its 32-bit value.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PixelFormat(pub u32);

impl PixelFormat {
    /// `PixelType_Gvsp_Undefined` — `PixelType.h` lines 35/38.
    pub const UNDEFINED: PixelFormat = PixelFormat(0xFFFF_FFFF);
    /// `PixelType_Gvsp_Mono8 = MONO | BIT_COUNT(8) | 0x0001` — line 45.
    pub const MONO8: PixelFormat = PixelFormat(MV_GVSP_PIX_MONO | (8 << 16) | 0x0001);
    /// `PixelType_Gvsp_BayerGR8` — line 55.
    pub const BAYER_GR8: PixelFormat = PixelFormat(MV_GVSP_PIX_MONO | (8 << 16) | 0x0008);
    /// `PixelType_Gvsp_BayerRG8` — line 56.
    pub const BAYER_RG8: PixelFormat = PixelFormat(MV_GVSP_PIX_MONO | (8 << 16) | 0x0009);
    /// `PixelType_Gvsp_BayerGB8` — line 57.
    pub const BAYER_GB8: PixelFormat = PixelFormat(MV_GVSP_PIX_MONO | (8 << 16) | 0x000A);
    /// `PixelType_Gvsp_BayerBG8` — line 58.
    pub const BAYER_BG8: PixelFormat = PixelFormat(MV_GVSP_PIX_MONO | (8 << 16) | 0x000B);

    /// Which family this format belongs to.
    #[must_use]
    pub fn class(self) -> PixelClass {
        match self.0 & MV_GVSP_PIX_COLOR_MASK {
            MV_GVSP_PIX_MONO => PixelClass::OneSamplePerPixel,
            MV_GVSP_PIX_COLOR => PixelClass::Interleaved,
            MV_GVSP_PIX_CUSTOM => PixelClass::Custom,
            _ => PixelClass::Unrecognised,
        }
    }

    /// Bits per pixel, from `MV_PIXEL_BIT_COUNT`.
    ///
    /// Returns `None` for [`PixelFormat::UNDEFINED`] and for any value whose bit-count
    /// field is zero: a format whose width is not stated is not reported as 0 bits, which
    /// would make a buffer-size calculation silently come out at zero.
    #[must_use]
    pub fn bits_per_pixel(self) -> Option<u32> {
        if self == PixelFormat::UNDEFINED {
            return None;
        }
        match (self.0 >> 16) & 0xFF {
            0 => None,
            n => Some(n),
        }
    }

    /// A conservative upper bound, in bytes, on an encoded image of this format at this
    /// size — the size of the buffer handed to `MV_CC_SaveImageEx3`.
    ///
    /// ⚠ Deliberately generous and deliberately not "the JPEG will be smaller than the
    /// raw frame". A JPEG of noise at quality 90 can exceed three bytes per pixel, and
    /// `MV_E_NOENOUGH_BUF` on a buffer that was *nearly* big enough would show up as an
    /// intermittently black camera pane. Three bytes per pixel plus a 64 KiB header
    /// allowance, with an unknown pixel width treated as four bytes.
    #[must_use]
    pub fn encode_buffer_bytes(self, width: u32, height: u32) -> usize {
        let per_pixel = match self.bits_per_pixel() {
            Some(bits) => bits.div_ceil(8).max(3),
            None => 4,
        };
        let pixels = u64::from(width) * u64::from(height);
        let bytes = pixels * u64::from(per_pixel) + 65_536;
        usize::try_from(bytes).unwrap_or(usize::MAX)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn mono8_decodes_to_one_sample_per_pixel_at_eight_bits() {
        assert_eq!(PixelFormat::MONO8.class(), PixelClass::OneSamplePerPixel);
        assert_eq!(PixelFormat::MONO8.bits_per_pixel(), Some(8));
        // 0x01000000 | 0x00080000 | 0x0001
        assert_eq!(PixelFormat::MONO8.0, 0x0108_0001);
    }

    #[test]
    fn every_eight_bit_bayer_format_reports_the_mono_class_not_the_colour_one() {
        // ⚠ The trap this module exists to document: a colour camera reports MONO.
        for f in [
            PixelFormat::BAYER_GR8,
            PixelFormat::BAYER_RG8,
            PixelFormat::BAYER_GB8,
            PixelFormat::BAYER_BG8,
        ] {
            assert_eq!(f.class(), PixelClass::OneSamplePerPixel, "0x{:08X}", f.0);
            assert_eq!(f.bits_per_pixel(), Some(8));
        }
    }

    #[test]
    fn the_bayer_values_are_the_headers_own() {
        assert_eq!(PixelFormat::BAYER_RG8.0, 0x0108_0009);
        assert_eq!(PixelFormat::BAYER_BG8.0, 0x0108_000B);
    }

    #[test]
    fn an_undefined_format_has_no_width_rather_than_a_width_of_zero() {
        assert_eq!(PixelFormat::UNDEFINED.bits_per_pixel(), None);
        assert_eq!(PixelFormat::UNDEFINED.class(), PixelClass::Unrecognised);
    }

    #[test]
    fn a_format_the_project_does_not_know_still_reports_its_width() {
        // 12-bit packed mono: not a named constant here, still decodable.
        let f = PixelFormat(MV_GVSP_PIX_MONO | (12 << 16) | 0x0006);
        assert_eq!(f.bits_per_pixel(), Some(12));
        assert_eq!(f.class(), PixelClass::OneSamplePerPixel);
    }

    #[test]
    fn the_encode_buffer_is_never_smaller_than_three_bytes_a_pixel() {
        let b = PixelFormat::MONO8.encode_buffer_bytes(2448, 2048);
        assert!(b >= 2448 * 2048 * 3, "{b}");
    }

    #[test]
    fn an_unknown_format_gets_the_larger_allowance_rather_than_a_guess() {
        let known = PixelFormat::MONO8.encode_buffer_bytes(100, 100);
        let unknown = PixelFormat::UNDEFINED.encode_buffer_bytes(100, 100);
        assert!(unknown > known, "unknown {unknown} should exceed known {known}");
    }

    #[test]
    fn a_zero_sized_frame_still_gets_a_header_allowance() {
        assert!(PixelFormat::MONO8.encode_buffer_bytes(0, 0) >= 65_536);
    }
}
