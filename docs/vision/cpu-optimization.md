# CPU Performance Optimization & Memory Management

## CPU Optimizations for Shape Matching (tiny components)

### Rayon Parallelism
```toml
# Cargo.toml
rayon = "1.10"
```

```rust
use rayon::prelude::*;

// Parallel match against multiple models
pub fn find_parallel(
    image: &Mat,
    models: &[ShapeModel],
    region: Option<Rect>,
    params: &FindParams,
) -> Vec<MatchResult> {
    models
        .par_iter()
        .filter_map(|model| {
            // Call single-model match (CPU path)
            match find_native_single(image, model, region, params) {
                Ok(mut matches) if !matches.is_empty() => Some(matches.remove(0)),
                _ => None,
            }
        })
        .collect()
}

// Parallel pyramid level processing (when independent)
pub fn process_pyramid_levels(image: &Mat, levels: u8) -> Vec<ResponseMap> {
    (0..levels)
        .into_par_iter()
        .map(|level| build_response_map_at_level(image, level))
        .collect()
}
```

- **Rayon**: Parallelize independent pyramid levels or multi-model searches.
  ```rust
  use rayon::prelude::*;
  models.par_iter().map(|m| match_one(image, m, roi)).collect()
  ```
- **SIMD**: Layout GradientFeature as SoA (separate x, y, ori arrays) for auto-vectorization.
- **Pre-allocation**: Reserve response maps and feature Vecs with known capacity.
- **ROI restriction**: Always search only around expected position from pickandplace.csv (±20-40 px).
- **Greediness + early reject**: High greediness on coarse levels to skip most windows.
- **Cache**: Keep hot data (response maps) in L1/L2; process tiles if image is large.

## Memory Management in Rust

- **Zero-copy FFI**: Pass image as `&[u8]` + width/height; never copy full Mat unless necessary.
- **Shared images**: `Arc<Bytes>` or `Arc<[u8]>` so Teach UI and matcher share the same buffer.
- **Avoid clones**: ShapeModel is large; pass `&ShapeModel` or use `Cow`.
- **Temporary buffers**: Use a bump/arena allocator or clear+reuse Vecs for feature extraction.
- **Drop early**: Explicitly drop large intermediate Mats/response maps after use.
- **Indexing**: Model index is small JSON; binary models loaded on demand only.

These practices keep latency low for real-time SMT place operations on CPU only.
