//! Native FFI bindings — the **Halcon** C interface.
//!
//! ## ✓ The camera half moved out, 2026-10-05
//!
//! This module used to describe both halves. The Hikvision MVS half is **written**, and it
//! lives in its own crate, `smt-mvs-ffi`, for the reason `smt-zmc-ffi` does: the workspace
//! sets `unsafe_code = "forbid"`, and the whole `unsafe` surface of this project is meant
//! to be a small number of directories a reviewer can read end to end. Putting MVS calls
//! here would have made `smt-vision` — the crate that does the geometry — an `unsafe`
//! crate too.
//!
//! So what remains below is the Halcon side, which is still unbound: the Halcon C/C++
//! headers are not in this workspace, exactly as the MVS ones were not until the owner
//! supplied them. See `docs/hikvision-sdk-findings.md` for how that closed, and
//! `smt_mvs_ffi` for the shape a completed Halcon binding should take.
//!
//! # ⚠ Not compiled by default, and not verified against the SDK here
//!
//! This module is behind the `hikvision-halcon-ffi` feature and is **off by default**,
//! because the Halcon SDK is not present in this workspace and cannot be linked.
//! The declarations below are the *shape* of the integration — the entry points a real
//! implementation calls, from the published SDK documentation — and every signature must
//! be verified against the installed header (`HalconC.h`) before use. Guessing a wrong signature here would be worse than a clear placeholder, so the
//! bodies are left `unimplemented` with the exact call each must make.
//!
//! `CLAUDE.md` is explicit: bind the **native** MVS C SDK and Halcon C/C++ API directly,
//! not the legacy `.NET` wrappers (`MvCameraControl.Net.dll`, `halcondotnet.dll`).
//!
//! ## What a real implementation does
//!
//! ✓ **Camera (Hikvision MVS):** done — `smt_mvs_ffi::MvsCamera`. Enumerate, create, open,
//! `TriggerMode = Off`, start grabbing, then per frame `MV_CC_GetImageBuffer` →
//! `MV_CC_SaveImageEx3` → `MV_CC_FreeImageBuffer`. Wiring it to
//! [`crate::camera::Camera`] is separate work and is deliberately not pretended at: that
//! trait is metadata-only by design, because the matcher works on the SDK's own buffer,
//! and the live view needed pixels first.
//!
//! **Matcher (Halcon):** load the `.shm` shape models with `read_shape_model`; per frame
//! wrap the MVS buffer as a Halcon `HImage` (`gen_image1` for 8-bit mono) and call
//! `find_shape_model` for the pose and score. Implement [`crate::matcher::ShapeMatcher`]
//! over these.
//!
//! That crosses the FFI boundary with `unsafe`. ⚠ When it is written, it belongs in a
//! crate of its own alongside `smt-zmc-ffi` and `smt-mvs-ffi` — not here. `smt-vision` is
//! where the geometry lives, and the point of the two-directory rule is that a reviewer
//! auditing `unsafe` never has to read the geometry to do it.

#![cfg(feature = "hikvision-halcon-ffi")]

// The MVS declarations that used to be sketched here are now real, in
// `smt-mvs-ffi/src/raw.rs`, each with its line number in `MvCameraControl.h`.
//
// The Halcon C interface would be linked similarly (`-lhalcon`), calling
// `read_shape_model` and `find_shape_model` through its C entry points. It is not
// included as live code, because the headers that define its handle types are not
// available here and the exact layouts must come from them — the same rule that governed
// the MVS binding until its headers arrived:
// `docs/MOTION-CONTROLLER-SELECTION.md` §14, "the headers, or nothing".

/// Marker so enabling the feature without completing the Halcon binding fails loudly at
/// build time rather than silently shipping a matcher that recognises nothing.
///
/// ⚠ A silent failure here is worse than a build error: a matcher that always reports no
/// detection reads as "vision refused this part", which on this machine means every part
/// goes to the reject station — and `stations.rs` records that the reject position is
/// `NotTaught`, so production would simply stop with no stated cause.
pub const FFI_BINDINGS_INCOMPLETE: () = {
    // Replace this with the real Halcon binding; then delete the compile_error.
    compile_error!(
        "smt-vision's Halcon binding is not implemented. Complete src/ffi.rs against the \
         installed Halcon headers before enabling the `hikvision-halcon-ffi` feature. \
         The camera side is done and lives in `smt-mvs-ffi`."
    )
};
