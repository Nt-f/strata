#!/usr/bin/env python3
"""Render a synthetic `material` asset (format v1 + material.json) with known ground truth.

    make_material_synthetic.py OUT_DIR [--frames 192] [--no-torch] [--grain none|u|v] [--seed 1]

A 30 x 30 cm sample on a tilted plane (part of a larger grey surface) with
* albedo: warm base + asymmetric coloured blobs + fine band-limited grain,
* roughness (perceptual, alpha = r^2): 0.3 for u < 0, 0.7 for u >= 0,
* normals from a height field of asymmetric Gaussian bumps (tilts up to ~25 deg),
* F0 = 0.04, Cook-Torrance GGX (Schlick F, separable Smith G) + Lambert,
lit by a torch 1 cm off the camera centre (1/r^2 and a 1 + a*theta^2 falloff), plus a constant
ambient term in every frame. The torch toggles every 6 frames, with ramps during the 3 settling
frames. Frames are rendered by world-space ray/plane intersection at 1920 x 1440, sRGB-encoded,
noised, clipped to 8 bit and encoded to HEVC (libx265). Logged poses carry ~2 mm / 0.2 deg noise.

Ground truth goes to OUT_DIR/truth.npz + truth.json (outside the bundle proper).
This file deliberately shares no code with material.py.
"""
import argparse, json, subprocess
from multiprocessing import Pool
from pathlib import Path
import numpy as np
import cv2

W, H = 1920, 1440
K = np.array([1452.0, 1452.0, 958.3, 722.7])
SIZE = 0.30                     # sample edge, metres
TRUTH_TEXEL = 0.00025           # truth maps at 0.25 mm
I0, A_FALL, AMBIENT, F0 = 0.26, -0.30, 0.30, 0.04
TORCH_OFF_CAM = np.array([0.010, 0.0, 0.0])     # ARKit camera axes
BG_ALBEDO, BG_ROUGH = np.array([0.28, 0.28, 0.28]), 0.6


def unit(x):
    return x / np.linalg.norm(x, axis=-1, keepdims=True)


def plane_frame():
    n = unit(np.array([0.15, 0.95, 0.25]))
    a = unit(np.cross(n, [0.0, 0.0, 1.0]))
    b = np.cross(n, a)
    ang = np.radians(28.0)
    u = np.cos(ang) * a + np.sin(ang) * b
    v = np.cross(n, u)
    o = np.array([0.12, -0.05, -0.35])
    return o, n, u, v


def make_truth(rng, grain="none"):
    N = int(round(SIZE / TRUTH_TEXEL))
    c = (np.arange(N) + 0.5) * TRUTH_TEXEL - SIZE / 2
    S, T = np.meshgrid(c, -c)                       # row 0 = max v (texture "up")
    alb = np.zeros((N, N, 3)) + [0.42, 0.33, 0.24]
    blobs = [((-0.08, 0.07), 0.025, (0.10, 0.25, 0.55)), ((0.06, 0.09), 0.018, (0.55, 0.15, 0.10)),
             ((0.09, -0.06), 0.030, (0.20, 0.45, 0.15)), ((-0.05, -0.09), 0.015, (0.65, 0.60, 0.15)),
             ((0.00, 0.00), 0.012, (0.08, 0.08, 0.10))]
    for (bs, bt), r, col in blobs:
        w = np.exp(-((S - bs) ** 2 + (T - bt) ** 2) / (2 * r * r))[..., None]
        alb = alb * (1 - w) + np.array(col) * w
    fine = cv2.GaussianBlur(rng.standard_normal((N, N)).astype(np.float32), (0, 0), 6)   # ~1.5 mm grain
    fine /= fine.std()
    alb = np.clip(alb * (1 + 0.12 * fine[..., None]), 0.02, 0.95)
    if grain != "none":
        # wood-like grain: streaks elongated along the grain axis, plus 2 mm dark joints every 7.5 cm
        # (board edges) running along it. Truth rows run along -v, columns along +u.
        g = rng.standard_normal((N, N)).astype(np.float32)
        sy, sx = (40, 2.5) if grain == "v" else (2.5, 40)          # long along v = along rows axis
        g = cv2.GaussianBlur(g, (0, 0), sigmaX=sx, sigmaY=sy)
        g /= g.std()
        across = S if grain == "v" else T
        g = g + 0.8 * np.sin(2 * np.pi * across / 0.006 + 2 * np.sin(2 * np.pi * (T if grain == "v" else S) / 0.11))
        alb = np.clip(alb * (1 + 0.18 * g[..., None]), 0.02, 0.95)
        joints = (np.abs(((across + 0.0375) % 0.075) - 0.0375) < 0.001)
        alb[joints] = [0.035, 0.03, 0.025]
    rough = np.where(S < 0, 0.3, 0.7)
    h = np.zeros((N, N))
    for _ in range(14):
        bs, bt = rng.uniform(-0.13, 0.13, 2)
        r = rng.uniform(0.004, 0.009)
        amp = rng.choice([-1, 1]) * r * rng.uniform(0.25, 0.45)
        h += amp * np.exp(-((S - bs) ** 2 + (T - bt) ** 2) / (2 * r * r))
    h += 0.0004 * np.sin(2 * np.pi * (S * 0.8 + T * 0.3) / 0.03)    # a gentle ridge pattern
    dhds = np.gradient(h, TRUTH_TEXEL, axis=1)
    dhdt = -np.gradient(h, TRUTH_TEXEL, axis=0)
    nrm = unit(np.stack([-dhds, -dhdt, np.ones_like(h)], -1))
    return alb.astype(np.float32), rough.astype(np.float32), nrm.astype(np.float32), h


def look_c2w(c, target, up_hint):
    f = unit(target - c)                     # camera forward = -z (ARKit)
    z = -f
    x = unit(np.cross(up_hint, z))
    y = np.cross(z, x)
    M = np.eye(4)
    M[:3, 0], M[:3, 1], M[:3, 2], M[:3, 3] = x, y, z, c
    return M


def trajectory(n_frames, rng):
    o, n, u, v = plane_frame()
    nk = 40
    pol = np.radians(np.linspace(0, 55, nk)) + np.radians(rng.uniform(-2, 2, nk))
    pol = np.abs(pol)
    az = np.arange(nk) * 2.39996 + rng.uniform(-0.2, 0.2, nk)
    dist = rng.uniform(0.25, 0.40, nk)
    tgt = o + (rng.uniform(-0.04, 0.04, (nk, 1)) * u + rng.uniform(-0.04, 0.04, (nk, 1)) * v)
    key = tgt + dist[:, None] * (np.sin(pol)[:, None] * (np.cos(az)[:, None] * u + np.sin(az)[:, None] * v)
                                 + np.cos(pol)[:, None] * n)
    # smooth path through the keyposes (Catmull-Rom), uniform in parameter
    P = np.vstack([key[:1], key, key[-1:]])
    Tg = np.vstack([tgt[:1], tgt, tgt[-1:]])
    out = []
    for s in np.linspace(0, nk - 1 - 1e-9, n_frames):
        k = int(s); a = s - k
        p0, p1, p2, p3 = P[k], P[k + 1], P[k + 2], P[k + 3]
        c = 0.5 * ((2 * p1) + (-p0 + p2) * a + (2 * p0 - 5 * p1 + 4 * p2 - p3) * a * a + (-p0 + 3 * p1 - 3 * p2 + p3) * a ** 3)
        t = Tg[k + 1] * (1 - a) + Tg[k + 2] * a
        roll = 0.6 * np.sin(s * 0.35)
        up = np.cos(roll) * v + np.sin(roll) * u
        out.append(look_c2w(c, t, up))
    return out


def ggx_shade(nw, l, vv, rough, f0):
    alpha = rough ** 2
    a2 = alpha ** 2
    h = unit(l + vv)
    nl = np.clip((nw * l).sum(-1), 0, 1)
    nv = np.clip((nw * vv).sum(-1), 1e-4, 1)
    nh = np.clip((nw * h).sum(-1), 0, 1)
    vh = np.clip((vv * h).sum(-1), 0, 1)
    D = a2 / (np.pi * (nh * nh * (a2 - 1) + 1) ** 2)
    def g1(c):
        return 2 * c / (c + np.sqrt(a2 + (1 - a2) * c * c))
    G = g1(np.maximum(nl, 1e-4)) * g1(nv)
    F = f0 + (1 - f0) * (1 - vh) ** 5
    spec = D * G * F / (4 * np.maximum(nl, 1e-4) * nv)
    return nl, spec


G = {}


def _init(truth):
    G.update(truth)


def render(args):
    c2w, level, seed = args
    rng = np.random.default_rng(seed)
    o, n, u, v = plane_frame()
    R, c = c2w[:3, :3], c2w[:3, 3]
    xs, ys = np.meshgrid(np.arange(W) + 0.0, np.arange(H) + 0.0)
    d_cv = np.stack([(xs - K[2]) / K[0], (ys - K[3]) / K[1], np.ones_like(xs)], -1)
    d = unit(d_cv @ (R @ np.diag([1, -1, -1])).T)
    t = ((o - c) @ n) / (d @ n)
    X = c + t[..., None] * d
    s_ = (X - o) @ u
    t_ = (X - o) @ v
    col = ((s_ + SIZE / 2) / TRUTH_TEXEL - 0.5).astype(np.float32)
    row = ((SIZE / 2 - t_) / TRUTH_TEXEL - 0.5).astype(np.float32)
    inside = (np.abs(s_) < SIZE / 2) & (np.abs(t_) < SIZE / 2)
    alb = cv2.remap(G["alb"], col, row, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    rough = cv2.remap(G["rough"], col, row, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    nt = cv2.remap(G["nrm"], col, row, cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    alb = np.where(inside[..., None], alb, BG_ALBEDO)
    rough = np.where(inside, rough, BG_ROUGH)
    nt = np.where(inside[..., None], nt, [0, 0, 1])
    nw = unit(nt[..., :1] * u + nt[..., 1:2] * v + nt[..., 2:3] * n)
    Lp = c + R @ TORCH_OFF_CAM
    lv = Lp - X
    r2 = (lv ** 2).sum(-1)
    l = lv / np.sqrt(r2)[..., None]
    vv = unit(c - X)
    fwd = -R[:, 2]
    th = np.arccos(np.clip((-l) @ fwd, -1, 1))
    E = level * I0 * (1 + A_FALL * th ** 2) / r2
    nl, spec = ggx_shade(nw, l, vv, rough, F0)
    rad = E[..., None] * (alb / np.pi + spec[..., None]) * nl[..., None] + AMBIENT * alb
    rad = rad + rng.standard_normal(rad.shape) * (0.002 + 0.004 * np.sqrt(np.clip(rad, 0, None)))
    rad = np.clip(rad, 0, 1)
    srgb = np.where(rad <= 0.0031308, 12.92 * rad, 1.055 * rad ** (1 / 2.4) - 0.055)
    return np.round(srgb * 255).astype(np.uint8)


def rot_noise(rng, deg):
    ax = unit(rng.standard_normal(3))
    return cv2.Rodrigues(ax * np.radians(rng.normal(0, deg)))[0]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("out")
    ap.add_argument("--frames", type=int, default=192)
    ap.add_argument("--no-torch", action="store_true", help="torch failed: every frame unlit, torch.ok=false")
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--workers", type=int, default=6)
    ap.add_argument("--grain", choices=["none", "u", "v"], default="none",
                    help="add a wood grain + 2 mm joints every 7.5 cm along this plane axis (written to material.json)")
    a = ap.parse_args()
    out = Path(a.out)
    (out / "stream").mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(a.seed)
    alb, rough, nrm, h = make_truth(rng, a.grain)
    np.savez_compressed(out / "truth.npz", albedo=alb, roughness=rough, normal=nrm, height=h)
    o, n, u, v = plane_frame()
    poses = trajectory(a.frames, rng)
    period, settle = 12, 3
    up_ramp, down_ramp = [0.3, 0.6, 0.85], [0.5, 0.2, 0.05]
    jobs, meta = [], []
    for i, P in enumerate(poses):
        k = i % period
        on = (k < period // 2) and not a.no_torch
        sett = (k % (period // 2)) < settle and not a.no_torch      # first frames after every toggle (and the start)
        if a.no_torch:
            lvl = 0.0
        elif sett:
            lvl = (up_ramp if on else down_ramp)[k % (period // 2)]
        else:
            lvl = 1.0 if on else 0.0
        jobs.append((P, lvl, a.seed * 100000 + i))
        Pn = P.copy()
        Pn[:3, :3] = rot_noise(rng, 0.2) @ P[:3, :3]
        Pn[:3, 3] += unit(rng.standard_normal(3)) * abs(rng.normal(0, 0.002))
        meta.append({"i": i, "t": 1000.0 + i / 30.0, "pose": Pn.reshape(-1).tolist(), "K": K.tolist(), "w": W, "h": H,
                     "track": "normal", "exp": 0.008333, "iso": 250, "ev": 0.0, "wb": [1.95, 1.0, 1.62],
                     "d": False, "torch": int(on), "torch_level": float(on) if not a.no_torch else None,
                     "torch_settling": bool(sett)})
    ff = subprocess.Popen(["ffmpeg", "-y", "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "rgb24", "-s", f"{W}x{H}",
                           "-r", "30", "-i", "-", "-vf", "scale=out_color_matrix=bt709:out_range=tv",
                           "-c:v", "libx265", "-crf", "14", "-preset", "fast", "-pix_fmt", "yuv420p",
                           "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709",
                           "-x265-params", "log-level=error", str(out / "stream/rgb.mov")], stdin=subprocess.PIPE)
    with Pool(a.workers, initializer=_init, initargs=({"alb": alb, "rough": rough, "nrm": nrm},)) as pool:
        for k, img in enumerate(pool.imap(render, jobs)):
            ff.stdin.write(img.tobytes())
            if k % 32 == 0:
                print("rendered", k, flush=True)
    ff.stdin.close()
    assert ff.wait() == 0
    (out / "stream/frames.jsonl").write_text("".join(json.dumps(m) + "\n" for m in meta))
    name = "Oak sample"
    (out / "capture.json").write_text(json.dumps({
        "format": "strata-capture", "version": 1, "app": "synthetic", "device": "synthetic", "os": "-",
        "mode": "ar", "name": name, "started": "2026-12-17T15:20:00Z", "duration_s": a.frames / 30,
        "stream": {"w": W, "h": H, "fps": 30, "codec": "hevc", "frames": a.frames, "depth_frames": 0},
        "stills": {"count": 0, "format": "jpg"}, "settings": {}, "exposure_locked": True, "white_balance_locked": True,
        "room": False, "mesh": False,
        "project": {"id": "Bedroom_20261217_150412", "asset": "oak_20261217_152000", "kind": "material",
                    "name": name, "anchor": None, "relocalized": False, "session_to_project": None}}, indent=1))
    (out / "material.json").write_text(json.dumps({
        "label": "oak floor", "applies_to": "floor",
        "plane": {"origin": o.tolist(), "normal": n.tolist(), "u": u.tolist(), "size": [SIZE, SIZE]},
        "repeat_m": None, "grain_axis": a.grain, "torch": {"level": 1.0, "period_frames": period, "ok": not a.no_torch},
        "exposure_locked": True, "white_balance_locked": True}, indent=1))
    (out / "truth.json").write_text(json.dumps({
        "texel_m": TRUTH_TEXEL, "size_m": SIZE, "I0": I0, "falloff_a": A_FALL, "ambient": AMBIENT, "F0": F0,
        "torch_offset_cam": TORCH_OFF_CAM.tolist(), "grain": a.grain, "joint_period_m": 0.075 if a.grain != "none" else None, "roughness_regions": {"u<0": 0.3, "u>=0": 0.7},
        "notes": "maps: row 0 = +v edge, col 0 = -u edge; normal is tangent space (u, v, n)"}, indent=1))
    print("wrote", out)


if __name__ == "__main__":
    main()
