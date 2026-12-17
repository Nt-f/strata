# strata-fast

Rust versions of the pipeline's hot loops. The Python stages use them automatically when built and
fall back to numpy otherwise (`STRATA_NO_FAST=1` forces numpy).

```
cd pipeline/fast && cargo build --release
```

| what | replaces | interface | measured |
|---|---|---|---|
| `strata-fast fuse-lidar JOB OUT` | `ingest.lidar_points` (LiDAR → coloured voxel points) | binary job/result files (see `src/fuse.rs`) | identical points, colours ±2 levels; ~11× faster and no 10M-row intermediate (the old path peaked ~20 GB on a room) |
| `libstrata_fast.so` → `sf_lm_fit` | `material.lm_fit` (per-texel GGX Levenberg–Marquardt) | ctypes, zero-copy numpy buffers | ~80× faster on the LM; same fit quality (the LM is path-sensitive on weak texels, so per-texel values match numpy only as well as numpy matches itself from a 1e-6 nudge) |

Checks: `tests/check_fast.py`, `tests/check_fast_material.py` (also run in CI).
