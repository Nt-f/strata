# Strata capture bundle — format v1

One capture = one folder, shared from the app as `<Name>_<yyyyMMdd_HHmmss>.zip`
(stored, not deflated: the payload is already compressed). The PC side
(`pipeline/ingest.py`) is the only consumer; everything heavy (frame selection,
SfM, depth resampling, LiDAR point fusion) happens there, so the app only has
to record faithfully.

All multi-byte binary values are **little-endian**. All JSON is UTF-8.

## Conventions

* **World frame** — ARKit world: metres, +Y up (gravity aligned), origin and
  heading = where the session started. Every pose in a bundle is in this frame.
* **Camera frame** — ARKit camera: +X right, +Y up, +Z backwards (the camera
  looks down −Z), expressed for the image *as stored* (native sensor landscape
  orientation; the app never rotates pixels).
  To get a COLMAP/OpenCV camera: `c2w_cv = c2w_arkit · diag(1, −1, −1, 1)`.
* **pose** — camera-to-world 4×4, **row-major**, 16 floats.
* **K** — `[fx, fy, cx, cy]` in pixels for the image as stored (`w`×`h`).
* **t** — seconds, the `ARFrame.timestamp` / `CMSampleBuffer` clock
  (mach absolute time, `CACurrentMediaTime` domain). All streams share it.

## Layout

```
capture.json            metadata (see below), written at start, rewritten at stop
log.txt                 diagnostics: thermal state, dropped frames, warnings
stream/rgb.mov          HEVC (or ProRes 422 Proxy if chosen), every recorded ARFrame,
                        one video frame per line of frames.jsonl, same order
stream/frames.jsonl     per-frame metadata
stream/depth.bin        LiDAR depth + confidence for every frame that had it
stream/depth_smooth.bin ARKit smoothedSceneDepth, same record format (optional)
stream/imu.bin          raw accelerometer, gyroscope, magnetometer + fused device motion (see below)
stream/features.bin     ARKit's raw feature points per frame, with persistent track IDs
stills/000000.jpg …     full-resolution stills (.jpg / .heic / .dng)
stills/stills.jsonl     per-still metadata
stills/depth.bin        depth captured with each still (record i = still index)
osmo/shots.jsonl        one line per DJI Osmo 360 photo taken by remote (see "Osmo 360")
rig/                    multi-camera experiment (see "Rig mode")
pro/                    Pro Camera mode (no ARKit; see below)
room/room.usdz          RoomPlan parametric model (if RoomPlan was on)
room/room.json          CapturedRoom, Codable JSON
mesh/mesh.ply           ARKit scene-reconstruction mesh at stop, world frame
worldmap.arworldmap     ARWorldMap at stop (relocalise a later capture into the same frame)
```

Every part is optional except `capture.json`.

### capture.json

```json
{
  "format": "strata-capture", "version": 1,
  "app": "1.0 (42)", "device": "iPhone16,1", "os": "iOS 26.1",
  "mode": "ar" | "pro" | "rig",
  "name": "Library", "started": "2026-12-17T00:37:04Z", "duration_s": 183.2,
  "stream": { "w": 3840, "h": 2160, "fps": 30, "codec": "hevc", "frames": 5496, "depth_frames": 5490 },
  "stills": { "count": 112, "format": "jpg" },
  "settings": { "...": "every user-facing toggle at capture time" },
  "exposure_locked": true, "white_balance_locked": true,
  "room": true, "mesh": true
}
```

### stream/frames.jsonl

One JSON object per line, line *n* = video frame *n*:

```json
{"i":0,"t":81234.5678,"pose":[16 floats],"K":[fx,fy,cx,cy],"w":3840,"h":2160,
 "track":"normal","exp":0.008333,"iso":400,"ev":0.0,"lux":1000,"kelvin":5600,
 "d":true,"blur":0.0123,"ang":0.42,"lin":0.13}
```

* `track` — `normal` | `limited:<reason>` | `notAvailable`.
* `exp` exposure duration s; `iso`; `ev` exposure offset; `lux`/`kelvin` from ARLightEstimate.
* `d` — a depth record with the same `i` exists in `depth.bin`.
* `blur` — on-device sharpness proxy (higher = sharper), optional.
* `ang`/`lin` — camera angular (rad/s) and linear (m/s) speed from consecutive poses.
* `wb` — device white-balance gains [r, g, b]; `lens` — lens position 0 (near)…1 (far);
  `eto` — exposure target offset (EV); `iso` here is the device ISO read for that frame.
* `ds` — a record exists in `depth_smooth.bin`; `fp` — number of feature points in `features.bin`.

### stills/stills.jsonl

```json
{"i":0,"file":"000000.jpg","t":81240.01,"pose":[16],"K":[4],"w":4032,"h":3024,
 "track":"normal","exp":0.01,"iso":320,"d":true,"source":"arkit-hires"}
```

`source`: `arkit-hires` (ARSession.captureHighResolutionFrame) or `stream`
(a stream frame promoted to a still because hi-res capture was unavailable).

### depth.bin

An append-only sequence of records (a crash loses at most the last one; a
truncated trailing record must be ignored by readers):

| bytes | type    | field                                                         |
|------:|---------|---------------------------------------------------------------|
| 4     | char[4] | magic `SDP1`                                                  |
| 4     | u32     | `i` — frame index (stream) or still index (stills)            |
| 8     | f64     | `t`                                                           |
| 2     | u16     | `w` (256 on current LiDAR devices)                            |
| 2     | u16     | `h` (192)                                                     |
| 4     | u32     | `nd` — byte length of compressed depth                        |
| 4     | u32     | `nc` — byte length of compressed confidence (0 = none)        |
| nd    | bytes   | raw DEFLATE (no zlib header) of `w*h` float16 depth, metres, row-major |
| nc    | bytes   | raw DEFLATE of `w*h` u8 confidence (0 low, 1 medium, 2 high)  |

Depth pixels map to the RGB image by plain scaling: pixel (u, v) of the depth
map covers RGB (u·W/w, v·H/h); its intrinsics are K scaled by w/W, h/H.
Depth is ARKit `sceneDepth` (raw, per frame; not the temporally smoothed one).
0 or non-finite = no measurement.

### imu.bin

Fixed 64-byte records, appended in batches (truncated tail = ignore):

| bytes | type     | field |
|------:|----------|-------|
| 1     | u8       | kind: 1 accelerometer (g), 2 gyroscope (rad/s), 3 device motion, 4 magnetometer (µT) |
| 3     | —        | padding |
| 8     | f64      | `t` (same clock as the camera) |
| 52    | f32 × 13 | kinds 1, 2, 4: x y z then zeros. Kind 3: quaternion x y z w, gravity xyz (g), user acceleration xyz (g), rotation rate xyz (rad/s) |

Raw sensor axes are CoreMotion device axes (portrait: x right, y toward the top, z out of the
screen). In OpenCV camera axes of the native image: `x_cv = −y_dev, y_cv = −x_dev, z_cv = −z_dev`.

### features.bin

Per stream frame: `char[4] "FPT1", u32 i, f64 t, u32 n, n × u64 id, n × f32[3] xyz` (ARKit world).
These are ARKit's own tracked points: 3D positions with IDs that persist across frames. There
are no 2D observations.

### Rig mode (rig/)

Experimental ultra-wide + wide capture without ARKit (AVCaptureMultiCamSession):

```
rig/wide.mov  rig/ultrawide.mov          HEVC, native orientation
rig/wide.jsonl rig/ultrawide.jsonl      {"i","t","K","w","h","exp","iso"}
rig/depth.bin                           LiDAR depth (indexes wide frames) when the device allows it
rig/imu.bin                             IMU, as above
rig/calibration.json                    per-camera intrinsics + extrinsics from AVCameraCalibrationData
```

Poses are solved on the PC (COLMAP rig: both cameras share one frame pose);
metric scale comes from the LiDAR depth.

### Osmo 360 (osmo/)

The phone presses the shutter of a DJI Osmo 360 over Bluetooth while ARKit tracks the phone. The
360° photos themselves stay on the camera's card. `osmo/shots.jsonl`, one line per shutter press:

```json
{"i":0,"t":81234.5678,"time":"2026-12-22T17:04:05.123Z","pose":[16 floats],"track":"normal",
 "trigger":"still","mounted":true,"mode":63,"done":81238.9,"result":"confirmed"}
```

* `pose` — the **phone's** camera pose at the press (absent if tracking wasn't normal). With
  `mounted` true the phone rode on the camera's pole, so camera = pose · one unknown fixed offset.
* `time` — wall clock (UTC) at the press, for matching with the camera's files (check its clock).
* `trigger` — `still` | `interval` | `button`; `mode` — the camera's DJI mode number (63 = 360° photo).
* `result` — `confirmed` (camera status showed it) | `accepted` (press acknowledged only) |
  `failed` | `unfinished` (session ended first).
* `stills/` holds a phone photo with depth from about the same moment (`source` = `osmo`).

### Pro Camera mode (pro/)

Plain AVFoundation stills / video from any lens (0.5×, 1×, 2×/5×, 48 MP, ProRAW):

```
pro/000000.dng|.heic|.jpg  pro/video_000.mov
pro/pro.jsonl          {"i","file","t","lens":"ultrawide|wide|tele","K"?,"w","h","exp","iso","q":[4],"g":[3]}
pro/depth.bin          LiDAR depth delivered with the photo (when the lens supports it)
pro/imu.bin            IMU, as above
```

No ARKit poses: COLMAP solves them; gravity (`g`) fixes the up direction and
depth fixes the scale.

## Projects (format `strata-project` v1)

A project groups many captures ("assets") of one place under one name. Every asset is a normal
capture bundle (everything above applies) plus a `project` block in its `capture.json` and, for
some kinds, one extra JSON file.

```
<project-id>/                       sanitized name + creation time, e.g. Bedroom_20261217_150412
  project.json
  assets/<asset-id>/                one capture bundle per asset (asset-id sanitized, unique)
```

Display names (anything the user typed) live only inside JSON; folder names are sanitized
(`[A-Za-z0-9_-]`, everything else → `_`).

### project.json

```json
{ "format": "strata-project", "version": 1,
  "id": "Bedroom_20261217_150412", "name": "Bedroom", "created": "2026-12-17T15:04:12Z",
  "anchor": "room_20261217_150530",            // asset whose world map defines the project frame, or null
  "assets": [ { "id": "...", "kind": "room|object|fixture|photos|material|reference|rig",
                "name": "Desk", "created": "...", "relocalized": true } ] }
```

The app rewrites project.json after every change; per-asset truth is the asset's own
`capture.json`, so the PC can rebuild the list from the folders if project.json is stale.

### Asset `capture.json` → `project`

```json
"project": { "id": "Bedroom_20261217_150412", "asset": "desk_20261217_151002", "kind": "object",
             "name": "Desk", "anchor": "room_20261217_150530",
             "relocalized": true,                    // session relocalized against the anchor's world map
             "session_to_project": [16 row-major] | null }
```

**Project frame** = the ARKit world of the anchor asset (normally the first room scan). Later AR
assets load the anchor's `worldmap.arworldmap` as their initial world map and do not record until
ARKit reports `normal` tracking after relocalizing, so their poses are already in the project frame
(`relocalized: true`, `session_to_project` = identity). If the user skips relocalization the asset
is recorded in its own session frame (`relocalized: false`, `session_to_project: null`) and the PC
must register it (e.g. against the anchor's COLMAP model). Treat on-device relocalization as a good
initial guess, not ground truth: the PC refines the anchor's poses (≈ cm) and re-checks others.

### Asset kinds

| kind | contents | extra file |
|---|---|---|
| `room` | full AR bundle (stream, depth, stills, mesh, world map) + RoomPlan `room/` | — |
| `object` | AR bundle at 1440p (lighter) + stills; one tapped object | `object.json` |
| `fixture` | posed stills only (`stills/`) of one small item (vent, smoke detector, outlet…) | `fixture.json` |
| `photos` | posed stills only (placement / reference photos) | — |
| `material` | AR bundle of a flat sample seen from up to 9 guided angles, exposure locked; torch toggled on/off only if enabled | `material.json` |
| `reference` | Pro Camera bundle (`pro/`, unposed) | — |
| `rig` | Rig bundle (`rig/`, unposed) | — |

`object.json`:
```json
{ "category": "table", "seed": [x,y,z],                 // tap point (project frame, metres)
  "box": { "center": [x,y,z], "size": [w,h,d], "yaw": rad, "supportY": y, "points": n } | null,
  "fit_source": "none" | "user-confirmed" | "scene-mesh", "fitted_at": "...",
  "extract": "later" | "object-capture",
                    // "later" (app >= build 125, quick LiDAR scan): box null; the PC (kit.py -> objects.py)
                    //   cuts the object out of mesh/mesh.ply around "seed" (support plane and room walls
                    //   dropped, connected surface from the seed) and fits the upright box
                    // "object-capture" (default from build 130): object/oc_images + object/model_oc.usdz;
                    //   from build 134 also "seed" + mesh/mesh.ply (LiDAR mesh seen before the detailed
                    //   scan), so the PC cuts out the object as above and registers the detailed model onto
                    //   it (yaw + translation; both metric, gravity up) -> kit objects/<id>/detail.obj
                    // "seed": crosshair point when Start was pressed (project frame); may be null
  "scan": { "triangles": n, "vertices": n, "triangles_in": n, "support_dropped": n,
            "frame": "object CAD frame (Z up), millimetres", "files": ["object/scan_mm.ply", ...] } }
```
The object's own mesh is cut from the LiDAR scene mesh on the phone with the same rules as the PC
kit (`kit.py crop_object_mesh`; StrataCore `ObjectMesh.crop`, cross-checked by `verify_core.py`):
`object/scan_mm.ply` and `object/scan_mm.stl` are in the object CAD frame (origin box base centre,
+X box local x, +Y = −box local z, +Z up, mm); `object/scan.obj` / `object/scan.usdz` are the same mesh
Y-up in metres for viewing.
`fixture.json`:
```json
{ "category": "smoke detector", "position": [x,y,z], "normal": [x,y,z],   // surface point + outward normal
  "measure": { "a": [x,y,z], "b": [x,y,z], "length": m } | null, "stills": [0,1,2] }
```
`material.json`:
```json
{ "label": "oak floor", "applies_to": "floor|wall|ceiling|object:<asset-id>|",
  "plane": { "origin": [x,y,z], "normal": [x,y,z], "u": [x,y,z], "size": [0.30, 0.30] },   // origin = CENTRE of the square
  "grain_axis": "u|v|none",                 // wood grain / pattern direction in the plane (u = screen ↔ at tap)
  "repeat_m": [w,h] | null, "torch": { "level": 1.0, "period_frames": 12, "enabled": false, "ok": false, "error": "torch disabled" },
  "torch_enabled": false, "angle_bins_covered": 7, "angle_bins_total": 9,   // bin 0 = overhead (<25°), 1-8 = 45° sectors at 25-65°
  "exposure_locked": true, "white_balance_locked": true }
```
With the torch disabled (the default) the PC fits in ambient mode. When it is enabled, each `frames.jsonl` line of a material asset also carries `"torch": 0|1` (the torch state the app
requested for that frame) and `"torch_level"` (what the device reported, null if unknown); frames in
the first 3 frames after a toggle are marked `"torch_settling": true`.

### Upright boxes (object.json, room kit)

Gravity-aligned box in the ARKit world (+Y up, metres). `center` is the box centre (not the base),
`size` = [width along local x, height, depth along local z] with width ≥ depth, and `yaw` (radians,
in (−π/2, π/2]) is a **right-handed rotation about +Y**: local x = (cos yaw, 0, −sin yaw), local
z = (sin yaw, 0, cos yaw). In Blender (Z up; ARKit (x, y, z) → Blender (x, −z, y)) this is simply
`rotation_euler.z = yaw`. `supportY` is the height of the surface the object stands on.

### RoomPlan elements (room/elements.json)

Next to RoomPlan's own `room.json` (Apple's `CapturedRoom` Codable, whose layout may change between
iOS versions) the app writes a flat, stable list:

```json
{ "version": 1, "story": 0,
  "elements": [ { "id": "UUID", "kind": "wall|door|window|opening|floor|object",
                  "category": "wall|door|window|opening|floor|table|sofa|storage|…",
                  "attributes": { "isOpen": true } ,               // when known
                  "parent": "UUID" | null,                       // e.g. window → wall
                  "transform": [16 row-major, ARKit world],      // element centre + orientation
                  "dimensions": [x, y, z],                       // metres, in element axes
                  "polygon": [[x,y,z], …] | [],                  // polygonCorners, element frame
                  "confidence": "high|medium|low" } ] }
```
Walls/doors/windows are planar: `dimensions` = [width, height, 0] in their local x/y; the element
faces along its local +z.

## Legacy

`ingest.py` also accepts the previous app's zips (`images/`, `depth/*.png`,
`sparse/0` with ARKit poses in COLMAP binary).

## On-device outputs

Everything the phone computes after a take lives inside the capture/asset folder and can be
regenerated (delete it and run the job again). The PC pipeline ignores all of it unless noted.

| path | written by | contents |
|---|---|---|
| `quality.json` | asset screen / post-take card | `QualityReport` (StrataCore `Quality.swift`): frames, duration, fps, tracking/depth/fast fractions, path length, pose jumps, gaps, median lux, exposure range, `grade` A–D/F, `score`, `issues[{severity 0-2, text}]` |
| `object/scan_mm.ply`, `scan_mm.stl`, `scan.obj`, `scan.usdz` | object scan finish | the object's own LiDAR mesh (see `object.json` → `scan`) |
| `object/model_oc.usdz`, `model_oc.json` | Object Capture job | textured photogrammetry model from `stills/` (reduced detail, Object Capture's own frame, metric when the stills carry LiDAR depth) |
| `ondevice/material/{albedo,roughness,normal}.png`, `preview.json` | material preview job | 512² quick fit of the sample square: median albedo (sRGB), highlight-ratio roughness, luminance-gradient normal (OpenGL convention, +Y up). Preview only; `material.py` is the real fit |
| `ondevice/material/{albedo,normal}_sharp.png`, `look.json` | material preview panel | the most detailed single view's maps, and the look chosen on the phone: `{"source": "blend"|"sharp", "rotation": deg, "tileCm": cm, "light": x, "shine": bool, "bumps": bool}`. `kit.py` carries it as the material's `look` (`rotation_deg`, `scale` = tileCm / measured sample size); the kit's `size_m` is scaled by it (`size_m_measured` keeps the original), `blender_build.py` turns the texture by `rotation_deg`, and phone maps follow `source`/`shine`/`bumps` |
| `ondevice/splat/preview.ply` | splat preview job | standard 3DGS binary PLY (x y z nx ny nz f_dc_0-2 opacity scale_0-2 rot_0-3; SH degree 0), ARKit world metres: LiDAR depth of ~240 tracked frames fused in a 1.2 cm voxel hash with video colour. Unoptimised; usable as a dense initialisation |
