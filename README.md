# Strata

iOS capture app for Gaussian splats, LiDAR and RoomPlan, plus the PC pipeline that turns its captures into trained splats.

```
iPhone/iPad Pro ──capture──▶ bundle (zip / Wi-Fi) ──▶ pipeline/ingest.py ──▶ COLMAP re-solve ─▶ LichtFeld ─▶ .ply / .sog
```

## Capture modes

| Mode | What it records | Poses |
|---|---|---|
| **AR + LiDAR** | Every camera frame (4K30 or 1440p60 HEVC) with pose, intrinsics and exposure; LiDAR depth + confidence for every frame; automatic full-res stills; scene mesh; ARWorldMap; optional **RoomPlan** model on the same session | ARKit, then refined on the PC (drift removed) |
| **Pro Camera** | Any lens: 0.5×, 1×, 2×, tele. 48 MP, ProRAW, HEIC/JPEG. LiDAR photo depth on the 1× + LiDAR lens. Motion-triggered interval shooting, video, 100 Hz CoreMotion | Solved on the PC; gravity from CoreMotion, metric scale from LiDAR |
| **Rig 0.5×+1×** *(experimental)* | Wide + ultra-wide video simultaneously (AVCaptureMultiCamSession), LiDAR depth on the wide camera, factory extrinsics | Solved on the PC |

ARKit cannot run alongside a second camera; Apple confirms there is no supported way. Rig mode is the alternative: both lenses and LiDAR at once, without live tracking.

Guidance while recording:

- **Coverage heat-map:** voxels go red → green as they're seen from more directions.
- **Arrow** toward under-covered areas.
- **Speed bar** with haptic "slow down" warnings.
- **Warnings** for low light, thermal state and dropped frames.
- **Loop-closure prompt**, plus storage-left estimate.
- **Exposure and white balance lock** at the start of recording.

Raw data is logged for later use on the PC:

- IMU at up to 200 Hz in every mode.
- ARKit's own feature tracks.
- Per-frame ISO, white-balance gains and lens position.
- Optionally, ARKit's smoothed depth.

Every capture carries a `log.txt` with diagnostics. Send it back if something misbehaves.

Bundle format: [docs/FORMAT.md](docs/FORMAT.md).

## Getting captures to the PC

- **Wi-Fi (fastest for multi-GB):**
  1. Library › *Wi-Fi transfer to PC*.
  2. Open the shown URL in a browser, or run `pipeline/ingest.py 'http://PHONE:8642/c/NAME.zip?k=KEY' -o out/NAME`.
- **Share as ZIP** (AirDrop etc.) from a capture's page.
- **Files app:** On My iPhone › Strata › Captures.

## PC pipeline

See [pipeline/README.md](pipeline/README.md). One command takes a capture to a web-ready splat:

```
python pipeline/ingest.py capture.zip -o out/room
```

## Building (no Mac needed)

GitHub Actions builds on macOS runners (Xcode 26, iOS 17+ deployment target):

- **Every push:** core tests run on Linux, then an iOS compile.
- **With signing secrets set:** the build is archived, cloud-signed and uploaded to TestFlight, with build number = run number + 100.

One-time setup:

1. **developer.apple.com › Certificates, IDs & Profiles › Identifiers › +**: register an App ID `com.ntf.strata` (explicit). To use another ID, set the repo variable `BUNDLE_ID`. The ID must exist before it appears in step 2.
2. **App Store Connect › Apps › +**: create the app and pick that bundle ID. An API key can't create the app record, so this step is manual.
3. **App Store Connect › Users and Access › Integrations › App Store Connect API**: create a key with the **Admin** role. Cloud-managed distribution signing needs Admin. Download the `.p8` file.
4. Add the secrets:
   ```
   gh secret set ASC_KEY_P8 < AuthKey_XXXXXXXXXX.p8
   gh secret set ASC_KEY_ID        # the 10-character key ID
   gh secret set ASC_ISSUER_ID     # the issuer UUID shown above the keys list
   gh secret set APPLE_TEAM_ID     # Membership details › Team ID
   ```
5. Push, or run the workflow manually. The build appears in TestFlight after Apple's processing, about 5–15 minutes.

Local core tests (Linux/macOS): `cd Packages/StrataCore && swift test`. Or in a container: `podman run --rm -v $PWD:/p -w /p/Packages/StrataCore swift:6.2 swift test`.

Layout:

- `App/`: the iOS app (SwiftUI, ARKit, RoomPlan, AVFoundation).
- `Packages/StrataCore`: platform-independent core: bundle records, depth codec, ZIP64 writer, coverage, still trigger. It is tested on Linux.
- `project.yml`: the XcodeGen spec. The `.xcodeproj` is generated in CI.
