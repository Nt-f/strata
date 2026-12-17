"""strata-fast fuse-lidar must match ingest.lidar_points_numpy (same voxels, positions, colours)
and be faster / leaner. Synthetic: a textured room box seen from N posed cameras.

    python -I tests/check_fast.py [N_VIEWS]
"""
import sys, time, tempfile, resource
from pathlib import Path
import numpy as np
import cv2

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ingest  # noqa: E402

N = int(sys.argv[1]) if len(sys.argv) > 1 else 60
rng = np.random.default_rng(1)
W, H, w, h = 1920, 1440, 256, 192
fx = fy = 1450.0
cx, cy = W / 2, H / 2
room = np.array([4.0, 2.6, 5.0])

def raycast_depth(c2w):
    """Depth (OpenCV camera z) of the room box interior, at depth resolution."""
    vv, uu = np.mgrid[0:h, 0:w]
    x = ((uu + 0.5) * W / w - cx) / fx
    y = ((vv + 0.5) * H / h - cy) / fy
    d = np.stack([x, y, np.ones_like(x)], -1) @ c2w[:3, :3].T            # world ray dirs (z-scaled)
    o = c2w[:3, 3]
    t = np.full(x.shape, np.inf)
    for ax in range(3):
        for wall in (0.0, room[ax]):
            with np.errstate(divide="ignore", invalid="ignore"):
                tt = (wall - o[ax]) / d[..., ax]
            tt[tt <= 1e-6] = np.inf
            t = np.minimum(t, tt)
    return t.astype(np.float32)          # ray param = camera z because rays have z = 1

with tempfile.TemporaryDirectory() as td:
    ds = Path(td)
    (ds / "images").mkdir()
    views, poses, cams = [], {}, {}
    for i in range(N):
        a = 2 * np.pi * i / N
        c = room / 2 + np.array([0.8 * np.cos(a), 0.2 * np.sin(3 * a), 0.8 * np.sin(a)])
        yaw = a + np.pi / 2
        R = np.array([[np.cos(yaw), 0, np.sin(yaw)], [0, 1, 0], [-np.sin(yaw), 0, np.cos(yaw)]])
        c2w = np.eye(4); c2w[:3, :3] = R; c2w[:3, 3] = c
        name = "f_%04d.jpg" % i
        img = (rng.random((H // 8, W // 8, 3)) * 255).astype(np.uint8)
        cv2.imwrite(str(ds / "images" / name), cv2.resize(img, (W, H), interpolation=cv2.INTER_NEAREST), [cv2.IMWRITE_JPEG_QUALITY, 92])
        d = raycast_depth(c2w)
        d[~np.isfinite(d)] = 0
        v = ingest.View(name=name, depth=(d, np.full((h, w), 2, np.uint8)))
        views.append(v); poses[name] = c2w; cams[name] = ("PINHOLE", W, H, [fx, fy, cx, cy])

    t = time.time()
    P1, C1 = ingest.lidar_points_numpy(views, poses, cams, ds, 0.02, 5.0)
    t_np = time.time() - t
    t = time.time()
    P2, C2 = ingest.lidar_points_fast(views, poses, cams, ds, 0.02, 5.0)
    t_rs = time.time() - t

def key(P):
    return np.floor(P / 0.02).astype(np.int64)

o1 = np.lexsort(key(P1).T); o2 = np.lexsort(key(P2).T)
P1, C1, P2, C2 = P1[o1], C1[o1], P2[o2], C2[o2]
fails = 0
def check(ok, msg):
    global fails
    print(("  ok   " if ok else "  FAIL ") + msg)
    fails += not ok
check(len(P1) == len(P2), "same point count (%d numpy, %d rust)" % (len(P1), len(P2)))
if len(P1) == len(P2):
    check(np.abs(P1 - P2).max() < 1e-6, "positions equal (max diff %.2e m)" % np.abs(P1 - P2).max())
    dc = np.abs(C1.astype(int) - C2.astype(int))
    # colour: rust box-average vs cv2 INTER_AREA (identical for integer ratios; JPEG decoders may differ by a level or two)
    check(np.percentile(dc, 99) <= 3, "colours match (p99 diff %d, max %d)" % (np.percentile(dc, 99), dc.max()))
print("numpy %.2f s, rust %.2f s (%.1fx); peak RSS %.0f MB" % (t_np, t_rs, t_np / max(t_rs, 1e-9),
      resource.getrusage(resource.RUSAGE_SELF).ru_maxrss / 1024))
print("PASS" if not fails else "FAIL (%d)" % fails)
sys.exit(1 if fails else 0)
