# Shape-based Matching Architecture (CPU-only)

High-level production design for Gradient-Orientation / meiqua-style Shape Matching in smt-vision.
No CUDA or GPU required. Optimized for tiny SMT components (0201, 01005).

## Key Modules
- model.rs
- ffi.rs (find_native / train_native)
- teach/api.rs (Axum endpoints)
- storage.rs

See the Rust sketches in the same directory.
