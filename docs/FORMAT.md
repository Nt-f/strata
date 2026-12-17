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

## Legacy

`ingest.py` also accepts the previous app's zips (`images/`, `depth/*.png`,
`sparse/0` with ARKit poses in COLMAP binary).
