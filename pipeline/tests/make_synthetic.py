#!/usr/bin/env python3
"""Build a format-v1 bundle from a legacy capture so ingest.py can be tested without a phone.

    make_synthetic.py LEGACY_DIR OUT_DIR [--drift 0.07] [--scale 0.5] [--limit N]

* stream/rgb.mov       the legacy images as an HEVC stream (downscaled by --scale)
* stream/frames.jsonl  ARKit-convention poses with a smooth random-walk drift added
                       (so the SfM + Sim3 stage has something to fix), plus K, track, speeds
* stream/depth.bin     256-wide LiDAR-like depth rendered by z-buffering the legacy points
                       through the TRUE poses, with confidence
* stills/              every 10th image at full res as a "still" (also drifted)
* truth.json           the undrifted poses, for checking the result
"""
import argparse, json, struct, subprocess, sys, zlib
from pathlib import Path
import numpy as np
import cv2

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ingest  # noqa: E402


def depth_record(i, t, d, c):
    dd = zlib.compress(d.astype("<f2").tobytes(), 6)[2:-4]      # strip zlib header/trailer -> raw deflate
    cc = zlib.compress(c.astype(np.uint8).tobytes(), 6)[2:-4]
    h, w = d.shape
    return struct.pack("<4sIdHHII", b"SDP1", i, t, w, h, len(dd), len(cc)) + dd + cc


def render_depth(P, c2w_cv, K, W, H, w, h):
    w2c = np.linalg.inv(c2w_cv)
    X = P @ w2c[:3, :3].T + w2c[:3, 3]
    z = X[:, 2]
    m = z > 0.1
    X, z = X[m], z[m]
    u = ((X[:, 0] / z * K[0] + K[2]) * w / W).astype(int)
    v = ((X[:, 1] / z * K[1] + K[3]) * h / H).astype(int)
    m = (u >= 0) & (u < w) & (v >= 0) & (v < h)
    d = np.full((h, w), np.inf, np.float32)
    np.minimum.at(d, (v[m], u[m]), z[m].astype(np.float32))
    d[~np.isfinite(d)] = 0
    c = np.where(d > 0, 2, 0).astype(np.uint8)
    return d, c


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("legacy")
    ap.add_argument("out")
    ap.add_argument("--drift", type=float, default=0.07, help="max drift, metres (rotation drift ~ 25 deg per metre of it)")
    ap.add_argument("--scale", type=float, default=0.5)
    ap.add_argument("--limit", type=int, default=0)
    ap.add_argument("--mode", choices=["ar", "pro"], default="ar", help="pro: unposed photos with gravity + LiDAR depth")
    ap.add_argument("--truth", help="COLMAP model with better poses for the same images (e.g. a verified re-solve); "
                                    "used as ground truth and for rendering depth. Default: the legacy poses themselves")
    a = ap.parse_args()
    src, out = Path(a.legacy), Path(a.out)
    meta, views = ingest.load_legacy(src)
    pts, _ = meta["legacy_points"]
    true_pose = {v.name: v.c2w for v in views}
    if a.truth:
        import pycolmap
        r = pycolmap.Reconstruction(a.truth)
        for im in r.images.values():
            c2w_cv = ingest.WORLD @ np.linalg.inv(np.vstack([im.cam_from_world().matrix(), [0, 0, 0, 1]]))
            true_pose["h_" + Path(im.name).stem + ".jpg"] = c2w_cv @ ingest.FLIP
        pts = np.array([p.xyz for p in r.points3D.values()]) @ ingest.WORLD[:3, :3].T
        views = [v for v in views if v.name in true_pose]
    if a.limit:
        views = views[:a.limit]
    rng = np.random.default_rng(1)
    n = len(views)
    walk = np.cumsum(rng.normal(size=(n, 6)), 0)
    walk = walk / np.abs(walk).max(0) * np.r_[[a.drift] * 3, [np.radians(a.drift * 25)] * 3]
    (out / "stream").mkdir(parents=True, exist_ok=True)
    (out / "stills").mkdir(exist_ok=True)
    frames_dir = out / "_frames"
    frames_dir.mkdir(exist_ok=True)
    lines, still_lines, truth = [], [], {}
    dbin, sbin = bytearray(), bytearray()
    prev = None
    for i, v in enumerate(views):
        img = cv2.imread(str(v.src))
        H, W = img.shape[:2]
        w_, h_ = int(W * a.scale) // 2 * 2, int(H * a.scale) // 2 * 2
        cv2.imwrite(str(frames_dir / f"{i:06d}.png"), cv2.resize(img, (w_, h_), interpolation=cv2.INTER_AREA))
        K = v.K * np.array([w_ / W, h_ / H, w_ / W, h_ / H])
        tp = true_pose[v.name]
        truth[i] = tp.reshape(-1).tolist()
        rx, ry, rz = walk[i, 3:]
        R = cv2.Rodrigues(np.array([rx, ry, rz]))[0]
        D = np.eye(4)
        D[:3, :3] = R
        D[:3, 3] = walk[i, :3]
        drifted = D @ v.c2w
        t = 1000.0 + i * 1.0               # legacy frames are ~1 s apart
        ang = lin = 0.0
        if prev is not None:
            ang = np.radians(ingest.rot_deg(prev, drifted))
            lin = float(np.linalg.norm(drifted[:3, 3] - prev[:3, 3]))
        prev = drifted
        lines.append(json.dumps({"i": i, "t": t, "pose": drifted.reshape(-1).tolist(), "K": K.tolist(), "w": w_, "h": h_,
                                 "track": "normal", "exp": 0.01, "iso": 200, "d": True, "ang": ang, "lin": lin}))
        dw = 192 if W < H else 256
        dh = 256 if W < H else 192
        d, c = render_depth(pts, tp @ ingest.FLIP, v.K, W, H, dw, dh)
        dbin += depth_record(i, t, d, c)
        if i % 10 == 0:
            k = i // 10
            cv2.imwrite(str(out / "stills" / f"{k:06d}.jpg"), img, [cv2.IMWRITE_JPEG_QUALITY, 93])
            still_lines.append(json.dumps({"i": k, "file": f"{k:06d}.jpg", "t": t + 0.001, "pose": drifted.reshape(-1).tolist(),
                                           "K": v.K.tolist(), "w": W, "h": H, "track": "normal", "d": True,
                                           "source": "arkit-hires"}))
            sbin += depth_record(k, t, d, c)
    (out / "stream/frames.jsonl").write_text("\n".join(lines) + "\n")
    (out / "stream/depth.bin").write_bytes(bytes(dbin) + b"SDP1\x00\x00")     # + truncated tail, must be ignored
    (out / "stills/stills.jsonl").write_text("\n".join(still_lines) + "\n")
    (out / "stills/depth.bin").write_bytes(bytes(sbin))
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-framerate", "10", "-i", str(frames_dir / "%06d.png"),
                    "-c:v", "libx265", "-crf", "16", "-pix_fmt", "yuv420p", "-tag:v", "hvc1",
                    str(out / "stream/rgb.mov")], check=True)
    for f in frames_dir.iterdir():
        f.unlink()
    frames_dir.rmdir()
    (out / "truth.json").write_text(json.dumps(truth))
    if a.mode == "pro":                      # turn the stills+stream into an unposed Pro-mode bundle
        import shutil
        (out / "pro").mkdir(exist_ok=True)
        pro_lines, pbin = [], bytearray()
        recs = ingest.read_depth_bin(out / "stream/depth.bin")
        frames = [json.loads(l) for l in (out / "stream/frames.jsonl").read_text().splitlines() if l]
        cap = cv2.VideoCapture(str(out / "stream/rgb.mov"))
        for f in frames:
            ok, img = cap.read()
            if not ok:
                break
            i = f["i"]
            cv2.imwrite(str(out / "pro" / f"{i:06d}.jpg"), img, [cv2.IMWRITE_JPEG_QUALITY, 93])
            R = np.array(truth[i]).reshape(4, 4)[:3, :3] @ ingest.FLIP[:3, :3]          # c2w, OpenCV camera axes
            g_cv = R.T @ np.array([0.0, -1.0, 0.0])                                    # gravity (down) in the camera
            g_dev = [-g_cv[1], -g_cv[0], -g_cv[2]]          # inverse of ingest.device_to_cv
            pro_lines.append(json.dumps({"i": i, "file": f"{i:06d}.jpg", "t": f["t"], "w": f["w"], "h": f["h"], "d": True,
                                         "source": "pro", "lens": "wide", "g": g_dev}))
            _, d, c = recs[i]
            pbin += depth_record(i, f["t"], d, c)
        (out / "pro/pro.jsonl").write_text("\n".join(pro_lines) + "\n")
        (out / "pro/depth.bin").write_bytes(bytes(pbin))
        shutil.rmtree(out / "stream")
        shutil.rmtree(out / "stills")
        (out / "capture.json").write_text(json.dumps({"format": "strata-capture", "version": 1, "mode": "pro", "name": "synthetic-pro"}))
    (out / "capture.json").write_text(json.dumps({"format": "strata-capture", "version": 1, "mode": "ar",
                                                   "name": "synthetic", "device": "test",
                                                   "stream": {"frames": n, "depth_frames": n}}))
    print(f"wrote {n} frames, {len(still_lines)} stills to {out}")


if __name__ == "__main__":
    main()
