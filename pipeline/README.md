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
VENV=/path/to/venv                                 # pycolmap 4.x, opencv, numpy
export SSL_CERT_FILE=/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem   # vocab-tree download
export SPLAT_TRANSFORM=/path/to/node_modules/.bin/splat-transform
$VENV/bin/python -I ingest.py capture.zip -o out/room
```

The LichtFeld binary defaults to `~/gaussians/LichtFeld-Studio/build-linux-release/LichtFeld-Studio`. Override it with `LICHTFELD=...`.

Optional: `pip install rawpy` for ProRAW (`.dng`) Pro-mode photos. HEIC is decoded with ffmpeg.

## Tests

- `tests/make_synthetic.py`: builds a format-v1 bundle from a legacy capture. It has a real HEVC stream, LiDAR depth rendered from a reference model, and optional injected drift. `--mode pro` builds an unposed Pro bundle instead.
- `tests/check_synthetic.py`: compares ingest's solve against ground truth. For the unposed case it checks metric scale and gravity.
- `tests/verify_core.py`: checks that the Swift core's ZIP64 and depth records read back in Python. Run `swift test` with `STRATA_TEST_OUT` set first.

Result on a real 245-image library capture: the reference solve is the verified COLMAP re-solve. Your phone's ARKit poses were off by 6.9 cm median (p90 12.9 cm); ingest brings that to 0.9 cm median (p90 2.1 cm).

## Room kit

Turns a project (many assets of one room in one ARKit frame, see `docs/FORMAT.md` "Projects") into a kit for a clean rebuild. Blender builds the scene by script. Agents add better models; they don't model freely in Blender.

```
$VENV/bin/python -I kit.py PROJECT_DIR_OR_ZIP -o OUT [--ingest-out DIR]
blender -b --factory-startup --python-exit-code 1 --python blender_build.py -- OUT/kit OUT/room.blend [--render-check]
```

`kit.py` writes `OUT/kit/`:

| Path | Contents |
|---|---|
| `kit.json` | Units m, ARKit world (+Y up). Lists: walls/doors/windows/openings/floor (RoomPlan `elements.json` of the anchor room), `objects` (scanned), `roomplan_objects` + `unscanned_objects` (upright boxes), `fixtures`, `materials`, `photos` (file, c2w row-major ARKit camera, K, w, h), `warnings`. |
| `refs/<asset>/` | Reference stills of room/photos/fixture assets. |
| `objects/<asset>/` | `box.json`, `photos/` + `photos.json`, `scan_mm.stl` / `scan_mm.ply`, `README.txt` (the agent's task). |
| `materials/<asset>/` | Fitted maps from `INGEST_OUT/<asset>/material/` (`albedo/normal/roughness/height.png`, `material_out.json` with `size_m`). Default `OUT/ingest` if present. Without it the raw sample asset is recorded. |

**Object scan.** `scan_mm.*` is the object asset's `mesh/mesh.ply`, processed as follows:

1. Cropped to the fitted box plus 3 cm.
2. Support-plane triangles removed: within 1.5 cm of `supportY` and |n_y| > 0.9.
3. Written in the **object CAD frame**: right-handed, Z up, **millimetres**:
   - origin = centre of the box base (`center − h/2`)
   - +X = box local x (width)
   - +Y = −(box local z)
   - +Z = up

The object CAD frame is the Blender object frame at `location = base`, `rotation_euler.z = yaw`. An agent reverse-engineers the scan in ScanRuler (MCP `scanruler`) and saves `model.stl|obj|glb|ply` into the same folder, in the same frame and units. On the next build the model replaces the box placeholder. Re-running `kit.py` never deletes `model.*`.

**Scene** (`blender_build.py`; ARKit (x, y, z) → Blender (x, −z, y)). The output is organised in collections: Architecture, Openings, Objects, Fixtures, Cameras, Placeholders.

- **Walls:** 10 cm solids, pushed outward from the room centroid. RoomPlan's facing direction is not trusted. The inner face lies on the RoomPlan plane, and the ends run past the corners by the wall thickness.
- **Openings:** doors, windows and openings are cut with applied Booleans and get placeholder frames.
- **Floor and ceiling:** the floor comes from the floor polygon, falling back to its rectangle, then to the hull of the wall bottoms. The ceiling sits at the top of the highest wall.
- **Objects:** each scanned object is its model or a box placeholder. Unscanned RoomPlan objects are boxes in Placeholders.
- **Fixtures:** discs oriented along the surface normal.
- **Materials:** fitted materials use Principled BSDF with box-projected object coordinates scaled to `size_m`. They go on floor, wall, ceiling or `object:<id>`; everything else is grey.
- **Cameras:** one per posed still, with intrinsics from K: lens = fx·36/max(w,h), shift from cx/cy. Each camera's `w`/`h` are stored as custom properties, and the photo is set as its background image.
- **Render check:** `--render-check` renders 3 cameras at about 320 px next to the .blend.

**Not placed:** unrelocalized assets (`relocalized: false`) are listed and flagged but left out of the scene.

**Test.** `tests/check_kit.py [--work DIR]` builds a synthetic project with `tests/make_kit_synthetic.py`: a rotated, offset 4×3.5×2.6 m room, two walls facing outward, a yaw-30° table with an asymmetric marker, fixtures, photos (one portrait), and a fitted material. It runs both scripts headless and checks:

- wall planes and heights (< 1 mm)
- door/window holes, by ray
- box corners, including the yaw sign
- the STL frame and units
- the Blender camera projection against a numpy pinhole (< 0.05 px)
- placement of a dropped-in `model.stl`, vertex by vertex
- the render-check PNGs

**Limitations:**

- **Pixel aspect:** square pixels are assumed (fx is used; fy/fx is stored on the camera).
- **Wall polygons:** RoomPlan wall polygons are used as given, without corner extension. The synthetic test has no wall polygons, so this path is untested.
- **Drop-in formats:** STL, OBJ and PLY drop-ins are tested. GLB goes through Blender's glTF importer (Y-up to Z-up) and is untested.
- **Model materials:** imported models lose their own materials. Meshes are merged, then get grey or `object:<id>`.
- **Frame registration:** `session_to_project` is not applied.
- **Anchor:** the anchor asset always counts as in the project frame, whatever its `relocalized` flag says.
- **Unit detection:** model units are taken as mm unless the extent shows metres.
- **Openings:** door/window frames are placeholders.
- **Non-anchor assets:** assets that weren't relocalized need PC registration before they can be placed.

## Materials

`material.py` turns a `material` asset into a tileable PBR material at real scale. A material asset is a phone video of a flat sample with the torch toggling on and off, and exposure and white balance locked (see `docs/FORMAT.md`, "Projects").

```
$VENV/bin/python -I material.py ASSET_DIR_OR_ZIP -o OUT [--texel-mm 0.5] [--free-f0] [--crop 0.8] [--debug]
```

Projects can call `material.process(asset_dir, out_dir, **opts)` directly. It returns the `material_out.json` dict.

How it works:

1. **Rectify.** Every frame is rectified onto the `material.json` plane at the chosen texel size. Frames are linearised with the inverse sRGB curve, anti-aliased, and saturated pixels are masked. ECC then registers the frames to each other to remove pose jitter.
2. **Isolate the torch.** Subtracting the torch-off frames from the torch-on frames leaves the torch's light alone.
3. **Fit the surface.** Each texel gets Lambert + GGX parameters: albedo, normal tilt and roughness, with F0 fixed at 0.04. The fit runs coarse to fine. The global torch intensity and its falloff are fitted once, at the coarsest level, and then held fixed. If the images will not register (a sample with too little texture), the logged poses are used as they are.
4. **Tile and orient.** The maps are cropped and made tileable. They are turned so the grain runs along texture X, using `grain_axis` from `material.json` or an estimate from a structure tensor. Thin dark joints are kept: when they repeat regularly, the tile is a whole number of joint spacings.
5. **Fallback.** Without a working torch (`torch.ok: false`), the albedo is the median of the frames, the normal map is flat and roughness is fixed at 0.5. `mode: "ambient"` in the output marks this case.

Output goes to `OUT/material/`:

| File | Contents |
|---|---|
| `albedo.png` | sRGB, 8-bit |
| `normal.png` | OpenGL convention, 16-bit |
| `roughness.png` | Perceptual roughness (Blender / glTF), 16-bit |
| `height.png` | 16-bit; the range in metres is in the JSON |
| `preview.png` | 2×2 tiling preview |
| `specular.png` | Only with `--free-f0` |
| `material_out.json` | Tile size in metres, fitted torch values, albedo scale, grain and joint decisions, notes |

Without a colour reference, absolute albedo depends on assuming F0 = 0.04. It is then capped so its 99th percentile is at most 0.9.

Tests:

- `tests/make_material_synthetic.py OUT [--grain v] [--no-torch]` renders a ground-truth asset.
- `tests/check_material.py ASSET OUT` runs the pipeline and scores the result.

Results on the default synthetic asset: albedo error 2 % (0.5 % chroma), roughness MAE 0.04 and 0.02 in the two regions, median normal error 0.8°, registration 0.3 mm and 0.01 % scale. The run takes about 2 minutes.

## Objects and phone results

- **Objects from scans:** `kit.py` cuts each scanned object out of its LiDAR mesh around the point aimed at
  when the scan started (`objects.py extract`), and places an Object Capture model in the room by registering it onto
  that cut-out (`objects.py register`; yaw and translation, scored scan to model because the phone keeps
  only a one-sided glimpse). The placed, textured model is `kit/objects/<id>/detail.obj`, and `blender_build.py`
  imports it. Tests: `tests/check_objects.py` and `tests/check_kit_objects.py` (the latter needs Blender).
- **Results for the phone:** `python results.py OUT_DIR CAPTURE_DIR` zips the corrected camera poses (in the
  phone's own convention, keyed like `stills.jsonl`), the trained splat with its `splat_to_session` matrix, and the
  pose-correction report. The phone doesn't import the zip yet: AirDrop the trained `.ply` and open it with
  Library › Open a splat file (tap "Upside down", because ingest trains in a +Y-down frame). Test:
  `tests/check_results.py`.

## Studio

Strata Studio is a graphical front end for everything above. It is a local web app: a Python standard-library server plus plain HTML/JS. It needs no npm and no build step, and works offline (the PlayCanvas engine is vendored under `studio/static/vendor/`, MIT).

```
python3 studio/studio.py [--port 8765] [--workspace ~/StrataStudio] [--no-browser]
```

It listens on 127.0.0.1 only and opens the browser. The sidebar has four pages:

- **Phone:** paste the address from the phone's *Send to PC* screen (`http://IP:8642/?k=KEY`). It lists the phone's projects and quick captures; **Download** streams one into the workspace and unpacks it. **Open from disk** links a capture or project folder in place, copies it, or unpacks a zip.
- **Workspace:** projects and captures with thumbnails. A project page groups its assets by kind and has **Build room kit** (`kit.py`) and **Build Blender scene** (`blender_build.py --render-check`). The Blender button is disabled, with the reason shown, when `blender` isn't found. An asset page has the matching actions:
  - Room, object and capture assets: **Make splat**, **Solve cameras only** (`--no-train`), **Pick frames only**, plus an options panel for the `ingest.py` flags.
  - Material assets: **Fit material** (`material.py`).

  Asset pages also show the pose-correction report (ARKit drift from `report.json`, plus a per-frame plot of ARKit vs. re-solved camera positions from `views.json` and `solve.npz`), the material maps (PC fit, phone preview and `ondevice/material/look.json`), and every viewable output.
- **Jobs:** one queue for pipeline runs (run one at a time) and a separate one for downloads and imports. Logs stream live, stage chips come from `stages.json`, and the LichtFeld `train.log` is tailed into the job log. **Cancel** kills the whole process group. History is kept in `WORKSPACE/jobs/`.
- **Settings:** paths for the pipeline Python, LichtFeld, splat-transform, Blender and `SSL_CERT_FILE`, with found/missing status. Jobs get them as `LICHTFELD`, `SPLAT_TRANSFORM` and `SSL_CERT_FILE`.

Viewers:

- **Gaussian splats** (`.ply` / `.sog`) and **meshes** (`.ply` / `.stl` / `.obj` / `.glb`) open in a WebGL 2 viewer with two camera modes:
  - **Orbit:** turntable; up stays up.
  - **Fly:** WASD, Q/E, mouse look.

  It also has **Reset view** and an up-axis switch. Trained splats are COLMAP +Y-down and are flipped by default; `scan_mm.*` / STL are Z-up.
- **Images** open in their own image viewer.
- **USDZ** files are listed but not viewable in the browser.

Workspace layout: `library/<item>/` holds the captures (a symlink for linked folders). Results go under `out/<item>/`: `ingest/<asset>/` for ingest and material output (the default `--ingest-out` for `kit.py`), `kit/`, and `room.blend`. Deleting from Studio only ever touches the workspace; a linked folder loses its link, never its files.

Test: `python3 studio/test_studio.py`. It uses a synthetic project and a loopback fake phone, with no GPU and no network.
