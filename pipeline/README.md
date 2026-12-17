# Strata PC pipeline

`ingest.py` takes a capture to a trained splat:

```
python ingest.py CAPTURE -o OUT [options]
```

CAPTURE can be a `.zip` file, an unpacked folder, or the phone's Wi-Fi transfer URL. It also accepts the older capture app's zips.

| Stage | What it does |
|---|---|
| extract | Unzips or downloads the capture. |
| select | Measures sharpness of every stream frame and picks well-spaced sharp keyframes (default about every 6 cm / 5°, at most 400). All stills are kept. Writes `dataset/images` and `dataset/depth`: LiDAR depth upsampled to 16-bit millimetre PNGs, 0 = none. |
| sfm | COLMAP features, then sequential matching plus ARKit-seeded spatial matching for loop closures, then incremental mapping. A robust Sim3 maps the result onto the ARKit camera centres: metric, gravity-up, drift removed. Views more than max(25 cm, 5× median) from ARKit are rejected as misregistrations. Pro/Rig captures without poses are rotated to CoreMotion gravity and scaled by LiDAR depth instead. |
| fuse | Back-projects high-confidence LiDAR depth through the refined poses. Voxel-merges it (1.5 cm; a voxel must be seen twice) and adds it to the SfM points. Writes `dataset/sparse/0`: COLMAP binary, +Y down. |
| train | Runs LichtFeld-Studio headless with `--use-depth-loss`, plus `--undistort` for non-pinhole cameras. |
| export | splat-transform: NaN and low-opacity cleanup, then writes `final/NAME.ply` and `final/NAME.sog`. |

Each stage is cached. `--from STAGE` redoes that stage and everything after it; `--until STAGE` (or `--no-train`) stops early. `report.json` records ARKit's measured drift, registration counts and point counts.

Useful options:

- `--max-frames` (default 400)
- `--stride-m` / `--stride-deg`: keyframe spacing
- `--frame-interval`: spacing for unposed video
- `--poses arkit`: skip SfM and trust ARKit
- `--iters`, `--max-cap`, `--train-args "..."`: passed to LichtFeld
- `--voxel` / `--max-depth`: LiDAR fusion

## Setup on this machine

```
VENV=/home/n/Downloads/splat/work/venv          # pycolmap 4.x, opencv, numpy
export SSL_CERT_FILE=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem   # vocab-tree download
export SPLAT_TRANSFORM=/home/n/Downloads/splat/tools/node_modules/.bin/splat-transform
$VENV/bin/python -I ingest.py capture.zip -o out/room
```

The LichtFeld binary defaults to `~/gaussians/LichtFeld-Studio/build-linux-release/LichtFeld-Studio`. Override it with `LICHTFELD=...`.

Optional: `pip install rawpy` for ProRAW (`.dng`) Pro-mode photos. HEIC is decoded with ffmpeg.

## Tests

- `tests/make_synthetic.py`: builds a format-v1 bundle from a legacy capture. It has a real HEVC stream, LiDAR depth rendered from a reference model, and optional injected drift. `--mode pro` builds an unposed Pro bundle instead.
- `tests/check_synthetic.py`: compares ingest's solve against ground truth. For the unposed case it checks metric scale and gravity.
- `tests/verify_core.py`: checks that the Swift core's ZIP64 and depth records read back in Python. Run `swift test` with `STRATA_TEST_OUT` set first.

Result on the 11 Forshay library capture: the reference solve is the verified COLMAP re-solve. Your phone's ARKit poses were off by 6.9 cm median (p90 12.9 cm); ingest brings that to 0.9 cm median (p90 2.1 cm).
