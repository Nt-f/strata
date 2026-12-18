#!/usr/bin/env python3
"""Strata ingest: capture bundle (zip or folder) -> COLMAP dataset -> trained splat.

    ingest.py CAPTURE.zip -o OUT [--max-frames 400] [--poses sfm|arkit] [--no-train]

Stages (each cached in OUT; --from STAGE redoes it and everything after it):
  extract  unzip the bundle into OUT/raw
  select   pick sharp, well-spaced views from the stream + all stills; write
           OUT/dataset/images and OUT/dataset/depth (16-bit PNG, millimetres, 0 = none)
  sfm      COLMAP re-solve seeded by ARKit (spatial + sequential matching), then
           a robust Sim3 back onto the ARKit camera centres: metric, gravity-aligned,
           and free of ARKit's drift
  fuse     LiDAR depth -> coloured points, merged with the SfM points; write
           OUT/dataset/sparse/0 (COLMAP binary, world: metres, +Y down, as COLMAP likes)
  train    LichtFeld-Studio headless with depth supervision
  export   splat-transform: NaN/low-opacity cleanup -> OUT/final/<name>.ply and .sog

Reads docs/FORMAT.md v1 bundles and the previous capture app's zips (legacy).
Run with the pycolmap venv's python (see pipeline/README.md).
"""
import argparse, json, math, os, shutil, struct, subprocess, sys, time, zipfile, zlib
from pathlib import Path

import cv2
import numpy as np

STAGES = ["extract", "select", "sfm", "fuse", "train", "export"]
FLIP = np.diag([1.0, -1.0, -1.0, 1.0])          # ARKit camera axes <-> OpenCV camera axes
WORLD = np.diag([1.0, -1.0, -1.0, 1.0])         # ARKit world (+Y up) -> output world (+Y down)
LICHTFELD = os.environ.get("LICHTFELD", str(Path.home() / "gaussians/LichtFeld-Studio/build-linux-release/LichtFeld-Studio"))
SPLAT_TRANSFORM = os.environ.get("SPLAT_TRANSFORM", "splat-transform")


def log(*a):
    print(time.strftime("[%H:%M:%S]"), *a, flush=True)


# ----------------------------------------------------------------------------- reading the bundle

def read_jsonl(p):
    if not p.exists():
        return []
    out = []
    for line in p.read_text().splitlines():
        line = line.strip()
        if line:
            try:
                out.append(json.loads(line))
            except json.JSONDecodeError:
                pass                                   # truncated last line after a crash
    return out


class LazyDepth:
    """One depth.bin record, decoded on access (depth, conf) and not cached: a long take holds
    thousands of records, and keeping them all decoded cost gigabytes."""
    __slots__ = ("path", "off", "w", "h", "nd", "nc")

    def __init__(self, path, off, w, h, nd, nc):
        self.path, self.off, self.w, self.h, self.nd, self.nc = path, off, w, h, nd, nc

    def load(self):
        with open(self.path, "rb") as f:
            f.seek(self.off)
            b = f.read(self.nd + self.nc)
        d = np.frombuffer(zlib.decompress(b[:self.nd], -15), "<f2").astype(np.float32).reshape(self.h, self.w)
        c = np.frombuffer(zlib.decompress(b[self.nd:], -15), np.uint8).reshape(self.h, self.w) if self.nc else None
        return d, c

    def __getitem__(self, k):
        return self.load()[k]

    def __iter__(self):
        return iter(self.load())


def read_depth_bin(p, lazy=False):
    """{i: (t, depth float32 HxW metres, conf uint8 HxW or None)}; with lazy=True {i: (t, LazyDepth)}
    (headers only, records decode on demand). Tolerant of a truncated tail; corrupt records are skipped."""
    recs = {}
    if not p.exists():
        return recs
    size = p.stat().st_size
    hdr = struct.Struct("<4sIdHHII")
    with open(p, "rb") as f:
        o = 0
        while o + hdr.size <= size:
            f.seek(o)
            magic, i, t, w, h, nd, nc = hdr.unpack(f.read(hdr.size))
            if magic != b"SDP1":
                log(f"warning: {p.name}: bad magic at byte {o}, stopping")
                break
            o += hdr.size
            if o + nd + nc > size:
                break
            recs[i] = (t, LazyDepth(p, o, w, h, nd, nc))
            o += nd + nc
    if lazy:
        return recs
    out = {}
    for i, (t, ld) in recs.items():
        try:
            out[i] = (t,) + tuple(ld.load())
        except Exception as e:
            log(f"warning: {p.name}: record {i} unreadable ({e})")
    return out


# ----------------------------------------------------------------------------- selection

IMU_KINDS = {1: "accel", 2: "gyro", 3: "motion", 4: "mag"}


def read_imu_bin(p):
    """imu.bin -> {kind_name: (t[N], values[N,13])}; tolerant of a truncated tail."""
    if not p.exists():
        return {}
    b = p.read_bytes()
    n = len(b) // 64
    rec = np.frombuffer(b[:n * 64], dtype=np.dtype([("kind", "u1"), ("pad", "u1", 3), ("t", "<f8"), ("v", "<f4", 13)]))
    return {IMU_KINDS.get(int(k), str(k)): (rec["t"][rec["kind"] == k], rec["v"][rec["kind"] == k]) for k in np.unique(rec["kind"])}


def read_features_bin(p):
    """features.bin -> {frame: (t, ids u64[n], xyz f32[n,3])}."""
    out = {}
    if not p.exists():
        return out
    b = p.read_bytes()
    o = 0
    while o + 20 <= len(b):
        magic, i, t, n = struct.unpack_from("<4sIdI", b, o)
        if magic != b"FPT1" or o + 20 + n * 20 > len(b):
            break
        o += 20
        ids = np.frombuffer(b, "<u8", n, o)
        o += n * 8
        xyz = np.frombuffer(b, "<f4", n * 3, o).reshape(n, 3)
        o += n * 12
        out[i] = (t, ids, xyz)
    return out


def pose16(v):
    return np.array(v, dtype=np.float64).reshape(4, 4)


class View:
    """One candidate training image."""
    __slots__ = ("name", "group", "src", "vidx", "K", "w", "h", "c2w", "t", "depth", "sharp", "track", "speed", "grav")

    def __init__(self, **kw):
        for s in self.__slots__:
            setattr(self, s, kw.get(s))

    @property
    def c2w_cv(self):                                  # OpenCV camera, ARKit world
        return self.c2w @ FLIP


def _depth(rec):
    return rec[1] if rec else None


def load_v1(raw):
    meta = json.loads((raw / "capture.json").read_text())
    views = []
    # AR mode: posed stream + posed stills
    frames = read_jsonl(raw / "stream/frames.jsonl")
    if frames and (raw / "stream/rgb.mov").exists():
        dep = read_depth_bin(raw / "stream/depth.bin", lazy=True)
        for n, f in enumerate(frames):
            views.append(View(name=f"s_{f['i']:06d}.jpg", group="stream", src=raw / "stream/rgb.mov", vidx=n,
                              K=np.array(f["K"], float), w=f["w"], h=f["h"], c2w=pose16(f["pose"]), t=f["t"],
                              depth=_depth(dep.get(f["i"])), sharp=f.get("blur"), track=f.get("track", "normal"),
                              speed=(f.get("ang", 0.0), f.get("lin", 0.0))))
    stills = read_jsonl(raw / "stills/stills.jsonl")
    if stills:
        dep = read_depth_bin(raw / "stills/depth.bin", lazy=True)
        for st in stills:
            views.append(View(name=f"h_{st['i']:06d}.jpg", group="still", src=raw / "stills" / st["file"], vidx=None,
                              K=np.array(st["K"], float), w=st["w"], h=st["h"], c2w=pose16(st["pose"]), t=st["t"],
                              depth=_depth(dep.get(st["i"])), track=st.get("track", "normal"), speed=(0.0, 0.0)))
    # Pro mode: unposed photos (any lens) + videos
    pro = read_jsonl(raw / "pro/pro.jsonl")
    if pro:
        dep = read_depth_bin(raw / "pro/depth.bin", lazy=True)
        for ph in pro:
            views.append(View(name=f"p_{ph['i']:06d}.jpg", group="pro-" + ph.get("lens", "wide"), src=raw / "pro" / ph["file"],
                              vidx=None, K=np.array(ph["K"], float) if ph.get("K") else None, w=ph["w"], h=ph["h"],
                              c2w=None, t=ph["t"], depth=_depth(dep.get(ph["i"])), track="normal", speed=(0.0, 0.0),
                              grav=np.array(ph["g"], float) if ph.get("g") else None))
    for vid in sorted((raw / "pro").glob("video_*.mov")) if (raw / "pro").exists() else []:
        cap = cv2.VideoCapture(str(vid))
        fps = cap.get(cv2.CAP_PROP_FPS) or 30
        n = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
        w, h = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH)), int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT))
        cap.release()
        for k in range(n):
            views.append(View(name=f"v{vid.stem[-3:]}_{k:06d}.jpg", group="pro-video-" + vid.stem, src=vid, vidx=k, K=None,
                              w=w, h=h, c2w=None, t=k / fps, depth=None, track="normal", speed=(0.0, 0.0)))
    # Rig mode: unposed wide (+ LiDAR) and ultra-wide streams
    imu = read_imu_bin(raw / "rig/imu.bin")
    if "motion" in imu:
        mt, mv = imu["motion"]
        motion = [{"g": list(v[4:7])} for v in mv]
    else:
        motion = read_jsonl(raw / "rig/motion.jsonl")
        mt = np.array([m["t"] for m in motion]) if motion else None
    for cam, tag in (("wide", "w"), ("ultrawide", "u")):
        lines = read_jsonl(raw / f"rig/{cam}.jsonl")
        if not lines or not (raw / f"rig/{cam}.mov").exists():
            continue
        dep = read_depth_bin(raw / "rig/depth.bin", lazy=True) if cam == "wide" else {}
        for n, f in enumerate(lines):
            g = None
            if mt is not None and len(mt):
                k = int(np.clip(np.searchsorted(mt, f["t"]), 0, len(mt) - 1))
                if abs(mt[k] - f["t"]) < 0.05:
                    g = np.array(motion[k]["g"], float)
            views.append(View(name=f"r{tag}_{f['i']:06d}.jpg", group="rig-" + cam, src=raw / f"rig/{cam}.mov", vidx=n,
                              K=np.array(f["K"], float) if f.get("K") else None, w=f["w"], h=f["h"], c2w=None, t=f["t"],
                              depth=_depth(dep.get(f["i"])), track="normal", speed=(0.0, 0.0), grav=g))
    return meta, views


def load_legacy(raw):
    """Previous app: images/*.jpg, depth/*.png (16-bit), sparse/0 with ARKit poses (COLMAP, OpenCV axes)."""
    import pycolmap
    r = pycolmap.Reconstruction(str(raw / "sparse/0"))
    views = []
    for im in sorted(r.images.values(), key=lambda im: im.name):
        cam = r.cameras[im.camera_id]
        p = list(cam.params)
        K = np.array([p[0], p[1], p[2], p[3]] if len(p) >= 4 and cam.model.name in ("PINHOLE", "OPENCV") else [p[0], p[0], p[1], p[2]])
        # the old app wrote COLMAP poses in a +Y-down world; WORLD (its own inverse) brings it back to ARKit +Y up
        c2w_cv = WORLD @ np.linalg.inv(np.vstack([im.cam_from_world().matrix(), [0, 0, 0, 1]]))
        dp = raw / "depth" / (Path(im.name).stem + ".png")
        views.append(View(name=f"h_{Path(im.name).stem}.jpg", group="still", src=raw / "images" / im.name, vidx=None,
                          K=K, w=cam.width, h=cam.height, c2w=c2w_cv @ FLIP, t=float(len(views)),
                          depth=("png", dp) if dp.exists() else None, sharp=None, track="normal", speed=(0, 0)))
    pts = np.array([p.xyz for p in r.points3D.values()]) @ WORLD[:3, :3].T if r.points3D else np.zeros((0, 3))
    cols = np.array([p.color for p in r.points3D.values()]) if r.points3D else np.zeros((0, 3), np.uint8)
    real = Path(raw).resolve()               # ingest links the input as <out>/raw: name it after the real folder
    meta = {"format": "legacy", "name": real.name if real.name != "raw" else real.parent.name, "mode": "ar",
            "legacy_points": (pts, cols)}
    return meta, views


# ----------------------------------------------------------------------------- selection

def sharpness(img):
    g = cv2.cvtColor(img, cv2.COLOR_BGR2GRAY)
    s = 640 / max(g.shape)
    if s < 1:
        g = cv2.resize(g, None, fx=s, fy=s, interpolation=cv2.INTER_AREA)
    return float(cv2.Laplacian(g, cv2.CV_32F).var())


def rot_deg(a, b):
    R = a[:3, :3].T @ b[:3, :3]
    return math.degrees(math.acos(max(-1.0, min(1.0, (np.trace(R) - 1) / 2))))


def keyframes(vs, stride_m, stride_deg):
    """Greedy: from the last key, look at the window of frames that moved 0.7..1.3 strides and keep the sharpest."""
    if not vs:
        return []
    def mot(a, b):
        return np.linalg.norm(a.c2w[:3, 3] - b.c2w[:3, 3]) / stride_m + rot_deg(a.c2w, b.c2w) / stride_deg
    first = max(vs[:max(1, min(len(vs), 15))], key=lambda v: v.sharp or 0)
    keys, last = [first], vs.index(first)
    while True:
        window = []
        for k in range(last + 1, len(vs)):
            m = mot(vs[last], vs[k])
            if m >= 0.7:
                window.append(k)
            if m > 1.3:
                break
        if not window:
            break
        best = max(window, key=lambda k: vs[k].sharp or 0)
        keys.append(vs[best])
        last = best
    return keys


def video_frames(path):
    cap = cv2.VideoCapture(str(path))
    n = 0
    while True:
        ok, img = cap.read()
        if not ok:
            break
        yield n, img
        n += 1
    cap.release()


def by_time(vs, interval):
    """Unposed video: the sharpest frame in each `interval`-second window."""
    out, bucket, start = [], [], None
    for v in vs:
        if start is None or v.t - start >= interval:
            if bucket:
                out.append(max(bucket, key=lambda x: x.sharp or 0))
            bucket, start = [], v.t
        bucket.append(v)
    if bucket:
        out.append(max(bucket, key=lambda x: x.sharp or 0))
    return out


TRACKED = ("normal", "limited:relocalizing")


def track_segments(items, track, t):
    """Tracked items (normal, or relocalizing: ARKit tracks fine while it looks for the project's saved room)
    split where the state switches between relocalizing and normal: each switch is a jump of the world frame.
    Returns lists of items in time order."""
    segs, cur, state = [], [], None
    for it in sorted((x for x in items if track(x) in TRACKED), key=t):
        st = track(it) == "limited:relocalizing"
        if state is not None and st != state:
            segs.append(cur)
            cur = []
        cur.append(it)
        state = st
    if cur:
        segs.append(cur)
    return segs


def consistent_tracking(views):
    """Marks posed views usable ("normal") when they lie in the largest consistently-tracked stretch; views
    outside it get track "limited:other-frame" (their poses are in a different ARKit world frame)."""
    posed = [v for v in views if v.c2w is not None]
    segs = track_segments(posed, lambda v: v.track, lambda v: v.t)
    if not segs:
        return
    keep = {id(v) for v in max(segs, key=len)}
    moved = 0
    for v in posed:
        if v.track in TRACKED:
            if id(v) in keep:
                v.track = "normal"
            else:
                v.track = "limited:other-frame"
                moved += 1
    if len(segs) > 1:
        log(f"tracking: {len(segs)} stretches in different ARKit world frames (relocalization); using the largest, "
            f"dropping {moved} views")


def select(meta, views, out, args):
    consistent_tracking(views)
    ok = lambda v: v.track == "normal" and v.speed[0] < args.max_ang_speed
    photos = [v for v in views if v.vidx is None and v.track == "normal"]
    videos = {}
    for v in views:
        if v.vidx is not None:
            videos.setdefault(v.src, []).append(v)
    picked = list(photos)
    budget = max(0, args.max_frames - len(picked))
    # sharpness for every video frame (one decode pass per video)
    for src, vs in videos.items():
        log(f"{src.name}: {len(vs)} frames; measuring sharpness")
        by_idx = {v.vidx: v for v in vs}
        for n, img in video_frames(src):
            if n in by_idx:
                by_idx[n].sharp = sharpness(img)
    posed_streams = {s: vs for s, vs in videos.items() if vs[0].c2w is not None}
    unposed = {s: vs for s, vs in videos.items() if vs[0].c2w is None}
    keys_all = []
    for src, vs in posed_streams.items():
        good = [v for v in vs if ok(v) and v.sharp is not None]
        if good:                                   # drop frames much blurrier than their neighbourhood
            sh = np.array([v.sharp for v in good])
            med = np.array([np.median(sh[max(0, i - 30):i + 30]) for i in range(len(sh))])
            good = [v for v, a, m in zip(good, sh, med) if a >= 0.55 * m]
        share = budget * len(vs) // max(1, sum(len(x) for x in videos.values()))
        sm, sd = args.stride_m, args.stride_deg
        keys = keyframes(good, sm, sd)
        while share > 0 and len(keys) > share:
            f = math.sqrt(len(keys) / share) * 1.05
            sm, sd = sm * f, sd * f
            keys = keyframes(good, sm, sd)
        log(f"{src.name}: {len(good)} usable, {len(keys)} keyframes (stride {sm:.3f} m / {sd:.1f} deg)")
        keys_all += keys
    # unposed video: wide (or the only stream) drives the timing; ultra-wide frames are matched to it in time
    lead = [s for s, vs in unposed.items() if not vs[0].group.startswith("rig-ultra")]
    for src in lead:
        vs = [v for v in unposed[src] if v.sharp is not None]
        share = budget * len(unposed[src]) // max(1, sum(len(x) for x in videos.values()))
        if any(s_.group == "rig-ultrawide" for s_ in views):
            share //= 2
        interval = args.frame_interval
        keys = by_time(vs, interval)
        while share > 0 and len(keys) > share:
            interval *= len(keys) / share * 1.05
            keys = by_time(vs, interval)
        log(f"{src.name}: {len(keys)} frames (one per {interval:.2f} s)")
        keys_all += keys
        for usrc, uvs in unposed.items():
            if uvs[0].group != "rig-ultrawide":
                continue
            ut = np.array([u.t for u in uvs])
            pair = []
            for k in keys:
                j = int(np.clip(np.searchsorted(ut, k.t), 0, len(ut) - 1))
                cand = [c for c in (j - 1, j, j + 1) if 0 <= c < len(ut) and abs(ut[c] - k.t) < 0.02]
                if cand:
                    pair.append(uvs[min(cand, key=lambda c: abs(ut[c] - k.t))])
            log(f"{usrc.name}: {len(pair)} frames paired with the wide camera")
            keys_all += pair
    if not videos and len(picked) > args.max_frames and all(v.c2w is not None for v in picked):
        for v in picked:
            v.sharp = sharpness(cv2.imread(str(v.src)))
        picked = keyframes(picked, args.stride_m, args.stride_deg)[:args.max_frames]
    picked += keys_all
    picked.sort(key=lambda v: (v.group, v.t))

    ds = out / "dataset"
    shutil.rmtree(ds, ignore_errors=True)
    (ds / "images").mkdir(parents=True)
    (ds / "depth").mkdir()
    for src in videos:
        want = {v.vidx: v for v in picked if v.src == src and v.vidx is not None}
        if not want:
            continue
        for n, img in video_frames(src):
            if n in want:
                cv2.imwrite(str(ds / "images" / want[n].name), img, [cv2.IMWRITE_JPEG_QUALITY, 95])
    for v in picked:
        if v.vidx is None:
            dst = ds / "images" / v.name
            if v.src.suffix.lower() in (".jpg", ".jpeg") and v.group == "still":
                shutil.copy(v.src, dst)
            else:
                img = read_any(v.src)
                if img is None:
                    log(f"warning: cannot read {v.src.name}, skipped")
                    continue
                cv2.imwrite(str(dst), img, [cv2.IMWRITE_JPEG_QUALITY, 95])
        if v.depth is not None and (ds / "images" / v.name).exists():
            write_depth_png(v, ds / "depth" / (Path(v.name).stem + ".png"), (v.w, v.h))
    picked = [v for v in picked if (ds / "images" / v.name).exists()]
    save_views(out / "views.json", picked, meta)
    log(f"dataset: {len(picked)} images, {sum(v.depth is not None for v in picked)} with depth")
    return picked


def read_any(p):
    img = cv2.imread(str(p), cv2.IMREAD_COLOR | cv2.IMREAD_IGNORE_ORIENTATION)
    if img is not None:
        return img
    if p.suffix.lower() == ".dng":
        try:
            import rawpy
            with rawpy.imread(str(p)) as r:
                return cv2.cvtColor(r.postprocess(use_camera_wb=True, output_bps=8, user_flip=0), cv2.COLOR_RGB2BGR)
        except ImportError:
            log("note: pip install rawpy to use DNG stills")
    tmp = p.with_suffix(".tmp.png")                   # HEIC etc. via ffmpeg
    if subprocess.run(["ffmpeg", "-v", "error", "-y", "-noautorotate", "-i", str(p), "-frames:v", "1", str(tmp)]).returncode == 0:
        img = cv2.imread(str(tmp))
        tmp.unlink()
        return img
    return None


def depth_metres(v, min_conf=1):
    """Depth map (metres, 0 = none) at LiDAR resolution, or None. Legacy PNGs are returned as-is (unknown units)."""
    if v.depth is None:
        return None
    if isinstance(v.depth, tuple) and isinstance(v.depth[0], str):
        return None
    try:
        d, c = v.depth.load() if isinstance(v.depth, LazyDepth) else v.depth
    except Exception as e:                        # corrupt record: treat as no depth
        log(f"warning: {v.name}: depth unreadable ({e})")
        return None
    d = np.where(np.isfinite(d), d, 0)
    if c is not None:
        d = np.where(c >= min_conf, d, 0)
    return d


def write_depth_png(v, dst, wh):
    if isinstance(v.depth, tuple) and isinstance(v.depth[0], str):
        shutil.copy(v.depth[1], dst)
        return
    d = depth_metres(v)
    if d is None:
        return
    valid = (d > 0).astype(np.float32)
    W, H = wh
    num = cv2.resize(d * valid, (W, H), interpolation=cv2.INTER_LINEAR)
    den = cv2.resize(valid, (W, H), interpolation=cv2.INTER_LINEAR)
    up = np.where(den > 0.5, num / np.maximum(den, 1e-6), 0)
    cv2.imwrite(str(dst), np.clip(up * 1000.0, 0, 65535).astype(np.uint16))


def save_views(p, views, meta):
    p.write_text(json.dumps({
        "name": meta.get("name"),
        "views": [{"name": v.name, "group": v.group, "K": list(v.K) if v.K is not None else None, "w": v.w, "h": v.h, "t": v.t,
                   "c2w": v.c2w.reshape(-1).tolist() if v.c2w is not None else None} for v in views]}))


# ----------------------------------------------------------------------------- SfM + alignment

def run_sfm(views, out, args):
    import pycolmap
    sfm = out / "sfm"
    shutil.rmtree(sfm, ignore_errors=True)
    sfm.mkdir(parents=True)
    db, img = sfm / "database.db", out / "dataset/images"
    eo = pycolmap.FeatureExtractionOptions()
    eo.sift.max_num_features = 8192
    eo.max_image_size = args.sfm_size
    for group in sorted({v.group for v in views}):
        g = [v for v in views if v.group == group]
        ro = pycolmap.ImageReaderOptions()
        ro.camera_model = "OPENCV" if "ultra" in group else "SIMPLE_RADIAL"
        Ks = [v.K for v in g if v.K is not None]
        if Ks:
            K = np.median(np.array(Ks), 0)
            f = (K[0] + K[1]) / 2
            ro.camera_params = f"{f},{f},{K[2]},{K[3]},0,0,0,0" if ro.camera_model == "OPENCV" else f"{f},{K[2]},{K[3]},0"
        pycolmap.extract_features(db, img, image_names=[v.name for v in g], camera_mode=pycolmap.CameraMode.SINGLE,
                                  reader_options=ro, extraction_options=eo)
    log("features done")
    priors = add_pose_priors(db, views)
    seq = pycolmap.SequentialPairingOptions()
    seq.overlap = 10
    pycolmap.match_sequential(db, pairing_options=seq)
    if priors and sum(v.c2w is not None for v in views) >= 0.8 * len(views):
        sp = pycolmap.SpatialPairingOptions()
        sp.max_num_neighbors = 40
        sp.max_distance = 3.0
        pycolmap.match_spatial(db, pairing_options=sp)
        log("matching done (sequential + ARKit-seeded spatial)")
    elif len(views) <= 350:
        pycolmap.match_exhaustive(db)
        log("matching done (sequential + exhaustive)")
    else:
        try:
            vt = pycolmap.VocabTreePairingOptions()
            pycolmap.match_vocabtree(db, pairing_options=vt)
            log("matching done (sequential + vocab tree)")
        except Exception as e:
            log(f"vocab-tree matching unavailable ({e}); sequential only")
    maps = pycolmap.incremental_mapping(db, img, sfm / "sparse")
    if not maps:
        return None
    r = max(maps.values(), key=lambda m: m.num_reg_images())
    log(f"SfM: {r.num_reg_images()}/{len(views)} registered, {r.num_points3D()} points, "
        f"reproj {r.compute_mean_reprojection_error():.2f}px")
    return r


def add_pose_priors(db_path, views):
    """Write ARKit camera centres as pose priors so match_spatial can find loop closures."""
    import pycolmap
    db = pycolmap.Database.open(str(db_path))
    try:
        by = {v.name: v for v in views}
        n = 0
        for im in db.read_all_images():
            v = by.get(im.name)
            if v is None or v.c2w is None:
                continue
            pp = pycolmap.PosePrior()
            pp.position = v.c2w[:3, 3].astype(np.float64)
            pp.coordinate_system = pycolmap.PosePriorCoordinateSystem.CARTESIAN
            pp.position_covariance = np.eye(3) * 0.05 ** 2
            try:
                pp.corr_data_id = im.data_id
            except Exception:
                pass
            db.write_pose_prior(pp)
            n += 1
        log(f"pose priors: {n}")
        return n > 0
    except Exception as e:
        log(f"pose priors unavailable ({e}); falling back to exhaustive matching")
        try:
            db.clear_pose_priors()
        except Exception:
            pass
        return False
    finally:
        db.close()


def align(r, views):
    """Sim3 taking the SfM model onto the ARKit camera centres. Returns {name: c2w_cv (ARKit world)}, cameras, points, stats."""
    import pycolmap
    by = {v.name: v for v in views}
    ims = [im for im in r.images.values() if im.name in by]
    src = np.array([im.projection_center() for im in ims])
    tgt = np.array([by[im.name].c2w[:3, 3] for im in ims])
    ro = pycolmap.RANSACOptions()
    ro.max_error = 0.10
    sim = pycolmap.estimate_sim3d_robust(src, tgt, ro)
    if sim is None:
        return None
    sim = sim["tgt_from_src"] if isinstance(sim, dict) else sim
    r.transform(sim)
    poses = {}
    for im in ims:
        poses[im.name] = np.linalg.inv(np.vstack([im.cam_from_world().matrix(), [0, 0, 0, 1]]))
    res = np.linalg.norm(np.array([poses[im.name][:3, 3] for im in ims]) - tgt, axis=1)
    # A view whose solved centre is far from where ARKit put it is a misregistration (repeated
    # texture, mirror, ...), not drift: drop it rather than train on a wrong camera.
    bad = res > max(0.25, 5 * np.median(res))
    if bad.any():
        log(f"rejecting {int(bad.sum())} misregistered views: " + ", ".join(f"{im.name} ({e:.2f} m)" for im, e in zip(ims, res) if e > max(0.25, 5 * np.median(res))))
        ims = [im for im, b in zip(ims, bad) if not b]
        tgt = tgt[~bad]
        res = res[~bad]
        for n in [n for n in poses if n not in {im.name for im in ims}]:
            del poses[n]
    rot = [rot_deg(poses[im.name] @ FLIP, by[im.name].c2w) for im in ims]
    stats = {"scale": float(sim.scale), "registered": len(ims), "total": len(views), "rejected": int(bad.sum()),
             "arkit_drift_m": {"median": float(np.median(res)), "p90": float(np.percentile(res, 90)), "max": float(res.max())},
             "arkit_drift_deg": {"median": float(np.median(rot)), "p90": float(np.percentile(rot, 90))}}
    cams = {}
    for im in ims:
        c = r.cameras[im.camera_id]
        cams[im.name] = (c.model.name, c.width, c.height, list(c.params))
    pts = np.array([p.xyz for p in r.points3D.values()]) if r.num_points3D() else np.zeros((0, 3))
    cols = np.array([p.color for p in r.points3D.values()]) if r.num_points3D() else np.zeros((0, 3), np.uint8)
    return poses, cams, (pts, cols), stats


def device_to_cv(g):
    """CoreMotion vector (device frame: x right, y toward the top, z out of the screen; portrait) ->
    OpenCV camera frame of the back camera's native image. ARKit defines the camera +x as running
    "from the front-facing camera toward the Home button" (= device -y), +y up in landscapeRight
    (= device +x) and +z out of the screen (= device +z); OpenCV flips y and z of that:
    x_cv = -y_dev, y_cv = -x_dev, z_cv = -z_dev."""
    return np.array([-g[1], -g[0], -g[2]])


def align_unposed(r, views, dataset):
    """No ARKit poses (Pro / Rig): rotate so gravity is -Y (ARKit-like world), scale by LiDAR depth."""
    by = {v.name: v for v in views}
    ims = [im for im in r.images.values() if im.name in by]
    c2w = {im.name: np.linalg.inv(np.vstack([im.cam_from_world().matrix(), [0, 0, 0, 1]])) for im in ims}
    downs = []
    for im in ims:
        g = by[im.name].grav
        if g is not None and np.linalg.norm(g) > 0.5:
            downs.append(c2w[im.name][:3, :3] @ (device_to_cv(g) / np.linalg.norm(g)))
    if len(downs) >= 3:
        down = np.mean(downs, 0)
        how = f"gravity from CoreMotion ({len(downs)} views)"
    else:                                              # images upright: camera +Y (cv) points down
        down = np.mean([c2w[n][:3, 1] for n in c2w], 0)
        how = "camera up-vectors (no gravity data)"
    down /= np.linalg.norm(down)
    target = np.array([0.0, -1.0, 0.0])
    v, c = np.cross(down, target), float(down @ target)
    vx = np.array([[0, -v[2], v[1]], [v[2], 0, -v[0]], [-v[1], v[0], 0]])
    R = np.eye(3) + vx + vx @ vx / (1 + c) if c > -0.999 else np.diag([1.0, -1.0, -1.0])
    # metric scale: LiDAR depth vs SfM depth at the observed keypoints
    ratios = []
    for im in ims:
        d = depth_metres(by[im.name], min_conf=1)
        if d is None:
            continue
        h, w = d.shape
        cam = r.cameras[im.camera_id]
        T = im.cam_from_world().matrix()
        for p2 in im.points2D:
            if not p2.has_point3D():
                continue
            X = r.points3D[p2.point3D_id].xyz
            z = (T[:3, :3] @ X + T[:3, 3])[2]
            u, vv = int(p2.xy[0] * w / cam.width), int(p2.xy[1] * h / cam.height)
            if 0 <= u < w and 0 <= vv < h and z > 0 and d[vv, u] > 0.2:
                ratios.append(d[vv, u] / z)
    scale = float(np.median(ratios)) if len(ratios) >= 50 else 1.0
    if len(ratios) < 50:
        log("warning: too little LiDAR overlap for metric scale; the model is in arbitrary units")
    S = np.eye(4)
    S[:3, :3] = R * scale
    poses = {}
    for n, M in c2w.items():
        P = S @ M
        P[:3, :3] /= scale                                 # keep rotations orthonormal
        poses[n] = P
    cams = {im.name: (r.cameras[im.camera_id].model.name, r.cameras[im.camera_id].width, r.cameras[im.camera_id].height,
                      list(r.cameras[im.camera_id].params)) for im in ims}
    pts = np.array([p.xyz for p in r.points3D.values()]) if r.num_points3D() else np.zeros((0, 3))
    cols = np.array([p.color for p in r.points3D.values()]) if r.num_points3D() else np.zeros((0, 3), np.uint8)
    pts = (pts * scale) @ R.T if len(pts) else pts
    stats = {"poses": "sfm-unposed", "registered": len(ims), "total": len(views), "up": how,
             "scale": scale, "scale_samples": len(ratios),
             "scale_spread": float(np.percentile(ratios, 75) / np.percentile(ratios, 25)) if len(ratios) >= 50 else None}
    return poses, cams, (pts, cols), stats


# ----------------------------------------------------------------------------- LiDAR fusion + COLMAP writer

FAST_BIN = os.environ.get("STRATA_FAST") or str(Path(__file__).resolve().parent / "fast/target/release/strata-fast")


def lidar_points(views, poses, cams, dataset, voxel, max_depth):
    """Coloured LiDAR points fused in a voxel grid. Uses the Rust strata-fast binary when built
    (pipeline/fast: `cargo build --release`), else the numpy path below (same maths, much more memory)."""
    if os.path.exists(FAST_BIN) and os.environ.get("STRATA_NO_FAST") != "1":
        try:
            return lidar_points_fast(views, poses, cams, dataset, voxel, max_depth)
        except Exception as e:
            log(f"strata-fast failed ({e}); falling back to numpy")
    return lidar_points_numpy(views, poses, cams, dataset, voxel, max_depth)


def lidar_points_fast(views, poses, cams, dataset, voxel, max_depth, min_count=2):
    import subprocess
    import tempfile
    with tempfile.TemporaryDirectory(dir=str(dataset.parent)) as td:
        job, outp = Path(td) / "job.bin", Path(td) / "out.bin"
        n = 0
        with open(job, "wb") as f:
            f.write(struct.pack("<4sIddI", b"SFJ1", 0, voxel, max_depth, min_count))
            for v in views:
                if v.name not in poses:
                    continue
                d = depth_metres(v, min_conf=2)
                if d is None:
                    continue
                h, w = d.shape
                model, W, H, p = cams[v.name]
                if model == "PINHOLE":
                    fx, fy, cx, cy = p[:4]
                else:
                    fx = fy = p[0]
                    cx, cy = p[1], p[2]
                f.write(struct.pack("<II4dII", w, h, fx, fy, cx, cy, W, H))
                f.write(np.ascontiguousarray(poses[v.name], "<f8").reshape(-1).tobytes())
                f.write(np.ascontiguousarray(d, "<f4").tobytes())
                path = str(dataset / "images" / v.name).encode()
                f.write(struct.pack("<I", len(path)) + path)
                n += 1
            f.seek(4)
            f.write(struct.pack("<I", n))
        r = subprocess.run([FAST_BIN, "fuse-lidar", str(job), str(outp)], capture_output=True, text=True)
        if r.returncode != 0:
            raise RuntimeError(r.stderr.strip() or "exit %d" % r.returncode)
        log(r.stderr.strip())
        b = outp.read_bytes()
        assert b[:4] == b"SFP1", "bad output magic"
        cnt = struct.unpack_from("<Q", b, 4)[0]
        rec = np.frombuffer(b, np.dtype([("p", "<f8", 3), ("c", "u1", 3)]), count=cnt, offset=12)
        return rec["p"].copy(), rec["c"].copy()


def lidar_points_numpy(views, poses, cams, dataset, voxel, max_depth):
    allp, allc = [], []
    for v in views:
        if v.name not in poses:
            continue
        d = depth_metres(v, min_conf=2)
        if d is None:
            continue
        h, w = d.shape
        model, W, H, p = cams[v.name]
        if model == "PINHOLE":
            fx, fy, cx, cy = p[:4]
        else:
            fx = fy = p[0]
            cx, cy = p[1], p[2]
        sx, sy = w / W, h / H
        vv, uu = np.mgrid[0:h, 0:w]
        m = (d > 0.1) & (d < max_depth)
        z = d[m]
        x = ((uu[m] + 0.5) / sx - cx) / fx * z
        y = ((vv[m] + 0.5) / sy - cy) / fy * z
        P = np.stack([x, y, z, np.ones_like(z)], 1) @ poses[v.name].T
        img = cv2.imread(str(dataset / "images" / v.name))
        if img is None:
            continue
        small = cv2.resize(img, (w, h), interpolation=cv2.INTER_AREA)
        allp.append(P[:, :3])
        allc.append(small[m][:, ::-1])
    if not allp:
        return np.zeros((0, 3)), np.zeros((0, 3), np.uint8)
    P, C = np.concatenate(allp), np.concatenate(allc)
    key = np.floor(P / voxel).astype(np.int64)
    _, first, inv = np.unique(key, axis=0, return_index=True, return_inverse=True)
    inv = inv.reshape(-1)
    cnt = np.bincount(inv)
    Pm = np.stack([np.bincount(inv, P[:, k]) for k in range(3)], 1) / cnt[:, None]
    Cm = np.stack([np.bincount(inv, C[:, k].astype(np.float64)) for k in range(3)], 1) / cnt[:, None]
    keep = cnt >= 2                                       # seen at least twice: drops single-frame flyers
    return Pm[keep], Cm[keep].round().astype(np.uint8)


def rot_to_quat(R):
    t = np.trace(R)
    if t > 0:
        s = math.sqrt(t + 1.0) * 2
        q = [0.25 * s, (R[2, 1] - R[1, 2]) / s, (R[0, 2] - R[2, 0]) / s, (R[1, 0] - R[0, 1]) / s]
    elif R[0, 0] > R[1, 1] and R[0, 0] > R[2, 2]:
        s = math.sqrt(1.0 + R[0, 0] - R[1, 1] - R[2, 2]) * 2
        q = [(R[2, 1] - R[1, 2]) / s, 0.25 * s, (R[0, 1] + R[1, 0]) / s, (R[0, 2] + R[2, 0]) / s]
    elif R[1, 1] > R[2, 2]:
        s = math.sqrt(1.0 + R[1, 1] - R[0, 0] - R[2, 2]) * 2
        q = [(R[0, 2] - R[2, 0]) / s, (R[0, 1] + R[1, 0]) / s, 0.25 * s, (R[1, 2] + R[2, 1]) / s]
    else:
        s = math.sqrt(1.0 + R[2, 2] - R[0, 0] - R[1, 1]) * 2
        q = [(R[1, 0] - R[0, 1]) / s, (R[0, 2] + R[2, 0]) / s, (R[1, 2] + R[2, 1]) / s, 0.25 * s]
    q = np.array(q)
    return q / np.linalg.norm(q)


def write_colmap(dst, views, poses, cams, pts, cols):
    """COLMAP text model in the output world (+Y down), then converted to binary with pycolmap."""
    import pycolmap
    txt = dst.parent / (dst.name + "_txt")
    shutil.rmtree(txt, ignore_errors=True)
    txt.mkdir(parents=True)
    names = [v.name for v in views if v.name in poses]
    with open(txt / "cameras.txt", "w") as f:
        for i, n in enumerate(names, 1):
            model, W, H, p = cams[n]
            f.write(f"{i} {model} {W} {H} {' '.join(f'{x:.10g}' for x in p)}\n")
    with open(txt / "images.txt", "w") as f:
        for i, n in enumerate(names, 1):
            c2w = WORLD @ poses[n]
            w2c = np.linalg.inv(c2w)
            q = rot_to_quat(w2c[:3, :3])
            tt = w2c[:3, 3]
            f.write(f"{i} {q[0]:.12g} {q[1]:.12g} {q[2]:.12g} {q[3]:.12g} {tt[0]:.12g} {tt[1]:.12g} {tt[2]:.12g} {i} {n}\n\n")
    P = (pts @ WORLD[:3, :3].T) if len(pts) else pts
    with open(txt / "points3D.txt", "w") as f:
        for k, (p, c) in enumerate(zip(P, cols), 1):
            f.write(f"{k} {p[0]:.6f} {p[1]:.6f} {p[2]:.6f} {int(c[0])} {int(c[1])} {int(c[2])} 0\n")
    shutil.rmtree(dst, ignore_errors=True)
    dst.mkdir(parents=True)
    r = pycolmap.Reconstruction(str(txt))
    r.write(str(dst))
    shutil.rmtree(txt)
    return r


def arkit_cams(views):
    return {v.name: ("PINHOLE", v.w, v.h, list(v.K)) for v in views}


def find_root(raw):
    """The capture folder inside an extracted bundle: the shallowest directory holding project.json,
    else capture.json (or a legacy sparse/0), ignoring macOS metadata such as __MACOSX and dot-folders."""
    def ok(p):
        return (p / "capture.json").exists() or (p / "sparse/0").exists()
    level = [raw]
    for _ in range(3):
        for p in level:                       # a project wins over the assets inside it
            if (p / "project.json").exists():
                return p
        for p in level:
            if ok(p):
                return p
        level = [c for p in level for c in sorted(p.iterdir())
                 if c.is_dir() and not c.name.startswith(("__MACOSX", "."))]
    sys.exit(f"no capture found in {raw} (expected capture.json or sparse/0)")


# ----------------------------------------------------------------------------- main

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("capture", help="capture or project: folder, .zip, or http(s) URL from the phone")
    ap.add_argument("-o", "--out", required=True)
    ap.add_argument("--from", dest="start", choices=STAGES, help="redo this stage and everything after it")
    ap.add_argument("--until", choices=STAGES, default="export")
    ap.add_argument("--max-frames", type=int, default=400)
    ap.add_argument("--stride-m", type=float, default=0.06)
    ap.add_argument("--stride-deg", type=float, default=5.0)
    ap.add_argument("--frame-interval", type=float, default=0.4, help="s; unposed video (Pro/Rig): one frame per interval")
    ap.add_argument("--max-ang-speed", type=float, default=1.2, help="rad/s; faster stream frames are skipped")
    ap.add_argument("--poses", choices=["sfm", "arkit"], default="sfm")
    ap.add_argument("--sfm-size", type=int, default=2016)
    ap.add_argument("--voxel", type=float, default=0.015)
    ap.add_argument("--max-depth", type=float, default=5.0)
    ap.add_argument("--iters", type=int, default=30000)
    ap.add_argument("--max-cap", type=int, default=3000000)
    ap.add_argument("--train-args", default="", help="extra LichtFeld args")
    ap.add_argument("--no-train", action="store_true")
    ap.add_argument("--train-objects", action="store_true", help="project mode: also train a splat per object scan")
    ap.add_argument("--assets", default="", help="project mode: only these asset ids or kinds (comma list)")
    args = ap.parse_args()
    if args.no_train:
        args.until = "fuse"

    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    raw = fetch(args.capture, out, redo=args.start == "extract")
    root = find_root(raw)
    if (root / "project.json").exists():
        run_project(root, out, args)
    else:
        process_capture(root, out, args)


def stage_book(out, args):
    """need(stage) / mark(stage) over <out>/stages.json, honouring --from and --until."""
    done_file = out / "stages.json"
    done = json.loads(done_file.read_text()) if done_file.exists() else []
    if args.start:
        done = [st for st in done if STAGES.index(st) < STAGES.index(args.start)]

    def need(stage):
        return stage not in done and STAGES.index(stage) <= STAGES.index(args.until)

    def mark(stage):
        done.append(stage)
        done_file.write_text(json.dumps(done))
    return need, mark


def fetch(capture, out, redo=False):
    """Downloads / extracts / links the capture into <out>/raw once (cached as the 'extract' stage)."""
    raw = out / "raw"
    marker = out / ".extracted"
    if marker.exists() and raw.exists() and not redo:
        return raw
    if raw.is_symlink():
        raw.unlink()
    shutil.rmtree(raw, ignore_errors=True)
    src = Path(capture)
    if capture.startswith(("http://", "https://")):
        import urllib.request
        dl = out / "capture.zip"
        log(f"downloading {capture.split('?')[0]} ...")
        with urllib.request.urlopen(capture) as resp, open(dl, "wb") as f:
            got, last = 0, time.time()
            while chunk := resp.read(8 << 20):
                f.write(chunk)
                got += len(chunk)
                if time.time() - last > 5:
                    log(f"  {got / 1e9:.2f} GB")
                    last = time.time()
        log(f"downloaded {got / 1e9:.2f} GB")
        src = dl
    if src.is_dir():
        raw.symlink_to(src.resolve())
    else:
        with zipfile.ZipFile(src) as z:
            z.extractall(raw)
    marker.write_text("1")
    return raw


def run_project(root, out, args):
    """Project mode: every asset by kind, then the room kit (docs/FORMAT.md -> Projects)."""
    here = str(Path(__file__).resolve().parent)          # sibling modules (kit, material), also under python -I
    if here not in sys.path:
        sys.path.insert(0, here)
    pj = json.loads((root / "project.json").read_text())
    assets = []
    for d in sorted((root / "assets").iterdir()) if (root / "assets").exists() else []:
        cj = d / "capture.json"
        if not d.is_dir() or not cj.exists():
            continue
        pb = json.loads(cj.read_text()).get("project") or {}
        assets.append((d, pb.get("kind", "?"), pb.get("name", d.name), pb))
    only = {x for x in args.assets.split(",") if x}
    if only:
        assets = [a for a in assets if a[0].name in only or a[1] in only]
    log(f"project '{pj.get('name')}' ({pj.get('id')}): {len(assets)} assets, anchor {pj.get('anchor')}")
    summary = {"project": pj.get("id"), "name": pj.get("name"), "anchor": pj.get("anchor"), "assets": {}}
    for d, kind, name, pb in assets:
        aout = out / "assets" / d.name
        aout.mkdir(parents=True, exist_ok=True)
        if pb.get("anchor") and not pb.get("relocalized") and kind in ("object", "fixture", "photos", "material"):
            log(f"  WARNING {name}: recorded without aligning to the room; its poses are in its own frame")
        log(f"--- {kind} '{name}' ({d.name})")
        entry = {"kind": kind, "name": name, "relocalized": pb.get("relocalized"), "out": str(aout)}
        try:
            if kind == "room":
                process_capture(d, aout, args)
            elif kind == "object":
                sub = argparse.Namespace(**vars(args))
                if not args.train_objects:
                    sub.until = "fuse" if STAGES.index(args.until) >= STAGES.index("fuse") else args.until
                process_capture(d, aout, sub)
            elif kind == "material":
                try:
                    import material
                except ImportError:
                    material = None
                if material is None:
                    log("  material.py not available; skipping fit")
                else:
                    entry["material"] = material.process(d, aout)
            elif kind in ("reference", "rig"):
                if not args.no_train and args.train_objects:
                    process_capture(d, aout, args)
                else:
                    log("  unposed reference asset: kept as-is (use --train-objects to solve/train it)")
            else:
                log("  posed stills: used directly by the room kit")
            entry["ok"] = True
        except SystemExit as e:              # one bad asset must not sink the project
            log(f"  FAILED: {e}")
            entry.update(ok=False, error=str(e))
        summary["assets"][d.name] = entry
    try:
        import kit
        log("--- room kit")
        summary["kit"] = kit.build_kit(root, out, ingest_out=out / "assets")
    except ImportError:
        log("kit.py not available; skipping the room kit")
    (out / "project_report.json").write_text(json.dumps(summary, indent=1, default=str))
    log("project done:", out / "project_report.json")


def process_capture(root, out, args):
    out.mkdir(parents=True, exist_ok=True)
    need, mark = stage_book(out, args)
    report_file = out / "report.json"
    report = json.loads(report_file.read_text()) if report_file.exists() else {}
    meta, views = load_v1(root) if (root / "capture.json").exists() else load_legacy(root)
    meta.setdefault("name", root.name)
    log(f"capture '{meta.get('name')}': {meta.get('format', 'strata-capture')}, {len(views)} candidate views")
    if (root / "stream" / "frames.jsonl").exists():
        try:
            sys.path.insert(0, str(Path(__file__).resolve().parent))
            import quality
            q = quality.report(root / "stream" / "frames.jsonl")
            report["quality"] = q
            log(quality.summary(q))
        except Exception as ex:  # never block ingest on the report
            log(f"quality report skipped: {ex}")

    if need("select"):
        picked = select(meta, views, out, args)
        mark("select")
    vj = json.loads((out / "views.json").read_text())
    names = {d["name"] for d in vj["views"]}
    picked = [v for v in views if v.name in names]

    if STAGES.index(args.until) < STAGES.index("sfm"):
        log(f"stopping after '{args.until}' (as asked)")
        report_file.write_text(json.dumps(report, indent=1))
        return
    dataset = out / "dataset"
    if need("sfm"):
        res = None
        if args.poses == "sfm":
            r = run_sfm(picked, out, args)
            posed = sum(v.c2w is not None for v in picked)
            if r is not None and r.num_reg_images() >= 0.6 * len(picked):
                res = align(r, picked) if posed >= max(3, 0.5 * len(picked)) else align_unposed(r, picked, dataset)
            if res is None and posed < len(picked):
                sys.exit("SfM failed and these views have no ARKit poses to fall back on")
            if res is None:
                log("SfM failed or registered < 60 % of views: falling back to ARKit poses")
        if res is None:
            poses = {v.name: v.c2w_cv for v in picked}
            res = (poses, arkit_cams(picked), (np.zeros((0, 3)), np.zeros((0, 3), np.uint8)), {"poses": "arkit"})
        poses, cams, (sp, sc), stats = res
        report["sfm"] = stats
        log("alignment:", json.dumps(stats))
        np.savez(out / "solve.npz", names=np.array(list(poses)), poses=np.array([poses[n] for n in poses]),
                 sfm_pts=sp, sfm_cols=sc, cams=json.dumps(cams))
        mark("sfm")
    z = np.load(out / "solve.npz", allow_pickle=False)
    poses = {str(n): p for n, p in zip(z["names"], z["poses"])}
    cams = {k: tuple(v) for k, v in json.loads(str(z["cams"])).items()}
    sp, sc = z["sfm_pts"], z["sfm_cols"]

    if need("fuse"):
        lp, lc = lidar_points(picked, poses, cams, dataset, args.voxel, args.max_depth)
        if "legacy_points" in meta and len(lp) == 0:     # old app: its sparse points are already LiDAR
            lp, lc = meta["legacy_points"]
            key = np.floor(lp / args.voxel).astype(np.int64)
            _, keep = np.unique(key, axis=0, return_index=True)
            lp, lc = lp[keep], lc[keep]
        log(f"points: {len(sp)} SfM + {len(lp)} LiDAR")
        P = np.concatenate([sp, lp]) if len(lp) else sp
        C = np.concatenate([sc, lc]) if len(lp) else sc
        if len(P) == 0:
            sys.exit("no points at all (no SfM, no LiDAR) - cannot initialise training")
        # images without a pose are removed from the dataset so the trainer never sees them
        for f in (dataset / "images").iterdir():
            if f.name not in poses:
                f.unlink()
                (dataset / "depth" / (f.stem + ".png")).unlink(missing_ok=True)
        write_colmap(dataset / "sparse/0", picked, poses, cams, P, C)
        report.update(images=len(poses), points_sfm=int(len(sp)), points_lidar=int(len(lp)))
        report_file.write_text(json.dumps(report, indent=1))
        mark("fuse")

    name = "".join(ch if ch.isalnum() or ch in "-_" else "_" for ch in str(meta.get("name") or "capture"))
    if need("train"):
        tr = out / "train"
        shutil.rmtree(tr, ignore_errors=True)
        pinhole = all(c[0] == "PINHOLE" for c in cams.values())
        depth = any((dataset / "depth").iterdir())
        cmd = [LICHTFELD, "--headless", "-d", str(dataset), "-o", str(tr), "--export", "ply",
               "-i", str(args.iters), "--max-cap", str(args.max_cap)]
        cmd += [] if pinhole else ["--undistort"]
        # real LiDAR only: never let the trainer silently fill gaps with monocular (MoGe-2) depth
        cmd += ["--use-depth-loss", "--depth-loss-mode=ssi-depth", "--no-depth-auto-generate"] if depth else []
        cmd += args.train_args.split()
        log("train:", " ".join(cmd))
        with open(out / "train.log", "w") as lf:
            rc = subprocess.run(cmd, stdout=lf, stderr=subprocess.STDOUT).returncode
        if rc != 0:
            sys.exit(f"LichtFeld failed (exit {rc}); see {out / 'train.log'}")
        mark("train")

    if need("export"):
        plys = sorted((out / "train").rglob("*.ply"), key=lambda p: p.stat().st_mtime)
        if not plys:
            sys.exit("no trained .ply found")
        fin = out / "final"
        fin.mkdir(exist_ok=True)
        st = SPLAT_TRANSFORM
        run = lambda *a: subprocess.run([st, "-q", "-w", *map(str, a)], check=True)
        run(plys[-1], "-N", "-V", "opacity,gt,0.02", fin / f"{name}.ply")
        run(fin / f"{name}.ply", fin / f"{name}.sog")
        report["final"] = [str(fin / f"{name}.ply"), str(fin / f"{name}.sog")]
        report_file.write_text(json.dumps(report, indent=1))
        mark("export")
        log("done:", *report["final"])


if __name__ == "__main__":
    main()
