//! Native FFI bindings — Hikvision MVS C SDK and the Halcon C interface.
//!
//! # The bindings moved out — this module is now documentation only
//!
//! The real camera bindings live in the quarantined crate **`smt-vision-ffi`**
//! (`MvsCamera`, implementing [`crate::frame::PixelCamera`] over
//! `libMvCameraControl.so`, loaded at runtime), and the ZMC303X motion bindings in
//! **`smt-zmc-ffi`** (`ZmcDriver`, implementing
//! `smt_link::topology::ZmcGantryMotion` over `libzmotion.so`). Both crates are
//! exempt from the workspace `unsafe_code = "forbid"` for exactly that reason, and
//! only `smt-app` wires them, behind `--features mvs-ffi,zmc-ffi`.
//!
//! What is **still not implemented** is the Halcon matcher side (`read_shape_model`
//! / `find_shape_model` over `HImage`): no Halcon SDK exists anywhere near this
//! workspace, and the pure-Rust `subpixel` module covers fiducial/chip alignment
//! without it. If Halcon is ever needed, it belongs in a third quarantined crate,
//! not here.
//!
//! The `hikvision-halcon-ffi` feature is retained as a **no-op compatibility
//! marker** so `cargo test --all-features` and existing invocations keep working;
//! it enables no code in this crate. The old `compile_error!` guard that made
//! `--all-features` fail is gone with the stub it guarded.

#![cfg(feature = "hikvision-halcon-ffi")]
