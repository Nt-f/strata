#!/usr/bin/env python3
"""Material sample -> tileable, physically scaled PBR maps.

    python material.py ASSET_DIR_OR_ZIP -o OUT [--texel-mm 0.5] [--free-f0] [--crop 0.8] [--debug]

Input: a `material` asset (docs/FORMAT.md, "Projects"): stream/rgb.mov + frames.jsonl with the torch
toggled on/off and exposure/WB locked, and material.json with the sample plane.
Output: OUT/material/{albedo,normal,roughness,height,preview[,specular]}.png + material_out.json.

Method
1. Every usable frame (tracking normal, not torch_settling) is linearised (inverse sRGB curve - an
   approximation: the iPhone's tone curve is not exactly sRGB) and rectified onto the sample plane
   through the plane homography (pose + K), anti-aliased, with saturated (any channel >= 250) and
   out-of-frame pixels masked.
2. Rectified frames are registered to their mean with ECC (affine) on a high-passed luminance image,
   iterated; the mean correction is removed so the result sits where the poses put it on average.
   Frames whose alignment fails are dropped. Frames are then re-rectified once with the correction.
3. flash-only = torch-on frame - mean of the torch-off frames within one torch period.
4. Per texel, per view: torch co-located with the camera (TORCH_OFFSET_CAM), irradiance
   I0 * (1 + a*theta^2) / r^2 (theta = angle off the camera axis), Lambert + Cook-Torrance GGX
   (separable Smith G, F = F0 since light ~ view). Unknowns per texel: albedo RGB (solved in closed
   form: variable projection), normal tilt (p, q) and roughness, by batched Levenberg-Marquardt with
   Huber weights over all texels at once, coarse to fine (texel x8, x4, x2, x1), each level
   regularised toward the previous one. The global falloff a and torch intensity I0 are fitted on
   the coarsest level (golden-section searches) and frozen. With F0 fixed at 0.04 the product
   albedo*I0 separates; with --free-f0, F0 (RGB) is fitted per texel and I0 is kept from the
   fixed-F0 search.
5. No torch (material.json torch.ok == false, or too few usable on/off frames): "ambient" mode,
   albedo = per-texel median of the rectified frames; normal flat, roughness 0.5.
6. Orientation: maps are turned so the grain runs along texture X (material.json grain_axis "u"/"v",
   else estimated with a structure tensor when its coherence > GRAIN_COHERENCE).
7. Tiling: centre crop (default 80 %), made periodic by cross-fading an overlap band (variance-
   preserving blend of the high-pass part). Thin dark seams (board joints, reveals) are detected in
   the row/column profiles; the overlap bands are placed between seams and, when seams are periodic,
   the tile is a whole number of seam periods so they continue across the wrap. Height =
   Frankot-Chellappa integration of the tiled normal map (periodic, so it tiles too), in metres.
"""
import argparse, json, math, os, sys, tempfile, time, zipfile
from pathlib import Path

import cv2
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
from ingest import read_jsonl, find_root, log  # noqa: E402

FLIP = np.diag([1.0, -1.0, -1.0, 1.0])          # ARKit camera axes <-> OpenCV camera axes
TORCH_OFFSET_CAM = np.zeros(3)                  # torch position in ARKit camera axes (m); real ~1 cm, treated as 0
PLANE_ORIGIN_IS_CENTRE = True                   # material.json plane.origin = centre of the sample square
SAT_LEVEL = 250                                 # 8-bit value at/above which an observation is dropped
F0_DIELECTRIC = 0.04
MIN_OBS = 6                                     # fewer valid views -> texel filled from neighbours
LEVELS = (8, 4, 2, 1)                           # texel-size factors, coarse to fine
AMBIENT_TARGET_P99 = 0.8
GRAIN_COHERENCE = 0.3                           # structure-tensor coherence above which grain is "clear"
ROUGH_SMOOTH_M = 0.008                          # neighbourhood for weakly constrained roughness (m)
SEAM_DIP = 0.3                                  # relative darkening of a row/column that counts as a seam
LUMA = np.array([0.2126, 0.7152, 0.0722], np.float32)


# ----------------------------------------------------------------------------- small helpers

def unit(x):
    return x / np.linalg.norm(x, axis=-1, keepdims=True)


def srgb_to_linear(x):
    return np.where(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055) ** 2.4)


def linear_to_srgb(x):
    x = np.clip(x, 0, 1)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * x ** (1 / 2.4) - 0.055)


LUT = srgb_to_linear(np.arange(256) / 255.0).astype(np.float32)


def blur_masked(img, mask, sigma):
    """Normalised convolution: Gaussian mean of img over mask."""
    m = mask.astype(np.float32)
    den = cv2.GaussianBlur(m, (0, 0), sigma)
    if img.ndim == 3:
        return cv2.GaussianBlur(img * m[..., None], (0, 0), sigma) / np.maximum(den, 1e-6)[..., None]
    return cv2.GaussianBlur(img * m, (0, 0), sigma) / np.maximum(den, 1e-6)


def fill_holes(img, ok):
    """Replace texels where ok is False by a normalised-convolution average of their neighbours."""
    img = img.astype(np.float32)
    if ok.all() or not ok.any():
        return img
    out = img.copy()
    todo = ~ok
    sigma = 1.5
    while todo.any() and sigma < 4 * max(img.shape[:2]):
        f = blur_masked(img, ok, sigma)
        den = cv2.GaussianBlur(ok.astype(np.float32), (0, 0), sigma)
        good = todo & (den > 1e-3)
        out[good] = f[good]
        todo &= ~good
        sigma *= 2
    return out


def down(img, valid, f):
    """Area-downsample by integer factor f with a validity mask."""
    if f == 1:
        return img, valid
    h, w = valid.shape
    sz = (w // f, h // f)
    m = valid.astype(np.float32)
    num = cv2.resize(img * m[..., None], sz, interpolation=cv2.INTER_AREA)
    den = cv2.resize(m, sz, interpolation=cv2.INTER_AREA)
    return (num / np.maximum(den, 1e-6)[..., None]).astype(np.float32), den > 0.95


# ----------------------------------------------------------------------------- loading

class Plane:
    def __init__(self, plane, texel, cams_c):
        o = np.asarray(plane["origin"], float)
        n = unit(np.asarray(plane["normal"], float))
        u = np.asarray(plane["u"], float)
        u = unit(u - (u @ n) * n)
        if np.mean((cams_c - o) @ n) < 0:          # the normal must face the cameras
            n = -n
        v = np.cross(n, u)
        sx, sy = [float(s) for s in plane["size"]]
        self.nx, self.ny = int(round(sx / texel)), int(round(sy / texel))
        self.texel = texel
        self.wm, self.hm = self.nx * texel, self.ny * texel
        centre = o if PLANE_ORIGIN_IS_CENTRE else o + sx / 2 * u + sy / 2 * v
        self.o, self.n, self.u, self.v = centre, n, u, v
        self.corner = centre - self.wm / 2 * u + self.hm / 2 * v     # (col 0, row 0) edge: -u, +v

    def texels(self, nx, ny):
        """World positions of texel centres of an nx x ny grid over the sample, (ny, nx, 3)."""
        tx, ty = self.wm / nx, self.hm / ny
        j, i = np.meshgrid(np.arange(nx) + 0.5, np.arange(ny) + 0.5)
        return self.corner + j[..., None] * tx * self.u - i[..., None] * ty * self.v

    def homography(self, c2w, K):
        """3x3 map from texture pixel (col, row, 1) to image pixel, for the full-res grid.
        Columns run along +u, rows along -v (row 0 = +v edge), so the texture is +Y up."""
        w2c = np.linalg.inv(c2w @ FLIP)
        R, t = w2c[:3, :3], w2c[:3, 3]
        x00 = self.corner + 0.5 * self.texel * self.u - 0.5 * self.texel * self.v
        A = np.stack([R @ (self.texel * self.u), R @ (-self.texel * self.v), R @ x00 + t], 1)
        Km = np.array([[K[0], 0, K[2]], [0, K[1], K[3]], [0, 0, 1.0]])
        return Km @ A


def load_asset(path, tmp):
    p = Path(path)
    if p.is_file() and p.suffix.lower() == ".zip":
        with zipfile.ZipFile(p) as z:
            z.extractall(tmp)
        p = Path(tmp)
    return find_root(p)


def read_frames(root):
    frames = read_jsonl(root / "stream/frames.jsonl")
    for k, f in enumerate(frames):
        f["_idx"] = k                                    # video frame = line order
        f["_c2w"] = np.array(f["pose"], float).reshape(4, 4)
    return frames


def decode(video, wanted):
    """Yield (index, RGB uint8) for the wanted frame indices, in order."""
    wanted = sorted(set(wanted))
    if not wanted:
        return
    cap = cv2.VideoCapture(str(video))
    k, wi = 0, 0
    while wi < len(wanted):
        if k < wanted[wi]:
            if not cap.grab():
                break
        else:
            ok, img = cap.read()
            if not ok:
                break
            yield k, np.ascontiguousarray(img[..., ::-1])
            wi += 1
        k += 1
    cap.release()
    if wi < len(wanted):
        log(f"warning: video ended at frame {k}, {len(wanted) - wi} wanted frames missing")


# ----------------------------------------------------------------------------- rectification + alignment

def rectify(rgb8, H, plane):
    """Linear, anti-aliased, rectified image + validity mask (in frame, unsaturated)."""
    lin = LUT[rgb8]
    sat = (rgb8 >= SAT_LEVEL).any(-1).astype(np.uint8)
    cx, cy = plane.nx / 2, plane.ny / 2
    pts = np.array([[cx, cy, 1], [cx + 1, cy, 1], [cx, cy + 1, 1]], float) @ H.T
    pts = pts[:, :2] / pts[:, 2:]
    s = math.sqrt(abs(np.cross(pts[1] - pts[0], pts[2] - pts[0])))    # source px per texel
    if s > 1.2:
        lin = cv2.GaussianBlur(lin, (0, 0), 0.45 * s)
    k = int(math.ceil(max(s, 1.0)))
    sat = cv2.dilate(sat, np.ones((2 * k + 1, 2 * k + 1), np.uint8))
    sz = (plane.nx, plane.ny)
    fl = cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP
    rect = cv2.warpPerspective(lin, H, sz, flags=fl, borderMode=cv2.BORDER_CONSTANT, borderValue=0)
    inb = cv2.warpPerspective(np.ones(rgb8.shape[:2], np.float32), H, sz, flags=fl, borderValue=0)
    st = cv2.warpPerspective(sat.astype(np.float32), H, sz, flags=fl, borderValue=1)
    return rect, (inb > 0.999) & (st < 1e-3)


def hp_image(rect, valid):
    lum = rect @ LUMA
    lp = blur_masked(lum, valid, 10)
    f = np.clip(lum / np.maximum(lp, 1e-5) - 1, -1, 1)
    return (f * valid).astype(np.float32)


class NoFlash(RuntimeError):
    """Flash fit impossible (too few torch on/off pairs); process() falls back to ambient mode."""


ECC_MIN_CC = 0.3                                # absolute floor on ECC correlation
ALIGN_MIN_FRACTION = 0.5                        # fewer frames registering -> keep the logged poses


def ecc_one(ref, feat, valid, W0, crit, max_shift=1e9):
    """Affine ECC of feat onto ref (warp maps ref -> feat coords). Starts from W0, or from a
    phase-correlation translation refined by a half-resolution translation-only ECC."""
    m8 = valid.astype(np.uint8)
    if W0 is None:
        win = cv2.createHanningWindow(ref.shape[::-1], cv2.CV_32F)
        (dx, dy), resp = cv2.phaseCorrelate(ref, feat, win)
        if resp < 0.03 or math.hypot(dx, dy) > max_shift:          # no clear peak: start from the pose
            dx = dy = 0.0
        W0 = np.array([[1, 0, dx], [0, 1, dy], [0, 0, 1.0]])
        try:
            h = cv2.resize(ref, None, fx=0.5, fy=0.5, interpolation=cv2.INTER_AREA)
            fh = cv2.resize(feat, None, fx=0.5, fy=0.5, interpolation=cv2.INTER_AREA)
            mh = cv2.resize(m8, None, fx=0.5, fy=0.5, interpolation=cv2.INTER_NEAREST)
            wt = np.array([[1, 0, dx / 2], [0, 1, dy / 2]], np.float32)
            _, wt = cv2.findTransformECC(h, fh, wt, cv2.MOTION_TRANSLATION, crit, mh, 3)
            W0[:2, 2] = wt[:, 2] * 2
        except cv2.error:
            pass
    w = W0[:2].astype(np.float32).copy()
    try:
        cc, w = cv2.findTransformECC(ref, feat, w, cv2.MOTION_AFFINE, crit, m8, 5)
    except cv2.error:
        return None
    W = np.eye(3)
    W[:2] = w
    return W, cc


def align(feats, valids, max_shift):
    """ECC-affine warps (3x3, ref -> frame coords) aligning every feature image to the mean.
    Returns (warps, ok) with ok[k] False for frames whose alignment failed."""
    n = len(feats)
    warps = [np.eye(3) for _ in range(n)]
    ok = np.ones(n, bool)
    cover = np.array([v.mean() for v in valids])
    ref = feats[int(np.argmax(cover))]
    crit = (cv2.TERM_CRITERIA_COUNT | cv2.TERM_CRITERIA_EPS, 80, 1e-6)
    sz = ref.shape[::-1]
    fl = cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP
    for it in range(3):
        ccs = np.zeros(n)
        ok[:] = True
        for k in range(n):
            r = ecc_one(ref, feats[k], valids[k], warps[k] if it else None, crit, max_shift)
            if r is None:
                ok[k] = False
                continue
            warps[k], ccs[k] = r
        med = np.median(ccs[ok]) if ok.any() else 0
        for k in range(n):
            shift = np.hypot(*warps[k][:2, 2])
            lin = np.abs(warps[k][:2, :2] - np.eye(2)).max()
            if ccs[k] < max(0.5 * med, ECC_MIN_CC) or shift > max_shift or lin > 0.05:
                ok[k] = False
        if it == 2 or ok.sum() < ALIGN_MIN_FRACTION * n:
            break
        acc = np.zeros_like(ref)
        cnt = np.zeros_like(ref)
        for k in np.flatnonzero(ok):
            acc += cv2.warpAffine(feats[k], warps[k][:2], sz, flags=fl)
            cnt += cv2.warpAffine(valids[k].astype(np.float32), warps[k][:2], sz, flags=fl)
        ref = (acc / np.maximum(cnt, 1)).astype(np.float32)
    if ok.sum() < ALIGN_MIN_FRACTION * n:              # registration unreliable (e.g. low texture)
        return [np.eye(3) for _ in range(n)], np.ones(n, bool), False
    if ok.any():
        M = np.linalg.inv(np.mean([warps[k] for k in np.flatnonzero(ok)], 0))
        warps = [W @ M for W in warps]
    return warps, ok, True


# ----------------------------------------------------------------------------- shading model

class Views:
    """Per-view constants for the fit: camera centre, torch position, torch axis, intensity factor."""

    def __init__(self, frames, gain):
        c2w = np.stack([f["_c2w"] for f in frames])
        self.C = c2w[:, :3, 3]
        self.L = self.C + np.einsum("kij,j->ki", c2w[:, :3, :3], TORCH_OFFSET_CAM)
        self.fwd = -c2w[:, :3, 2]
        self.gain = np.asarray(gain, float)


def geometry(X, views, plane):
    """Tangent-space light/view/half vectors, gain/r^2 and theta^2 for texels X (T,3) x views."""
    B = np.stack([plane.u, plane.v, plane.n], 1)                          # world -> tangent: @ B
    dl = views.L[None] - X[:, None]
    r2 = (dl ** 2).sum(-1)
    l = dl / np.sqrt(r2)[..., None]
    vv = unit(views.C[None] - X[:, None])
    th = np.arccos(np.clip(-(l * views.fwd[None]).sum(-1), -1, 1))
    lt, vt = (l @ B).astype(np.float32), (vv @ B).astype(np.float32)
    ht = unit(lt + vt)
    return lt, vt, ht, (views.gain[None] / r2).astype(np.float32), (th ** 2).astype(np.float32)


def bases(theta, geo, a):
    """Diffuse and specular basis per (texel, view): model_c = kd_c * Dk + ks_c * Sk."""
    lt, vt, ht, ir2, th2 = geo
    p, q, rho = theta[:, 0:1], theta[:, 1:2], theta[:, 2:3]
    nz = 1 / np.sqrt(1 + p * p + q * q)
    nl = (p * lt[..., 0] + q * lt[..., 1] + lt[..., 2]) * nz
    nv = (p * vt[..., 0] + q * vt[..., 1] + vt[..., 2]) * nz
    nh = (p * ht[..., 0] + q * ht[..., 1] + ht[..., 2]) * nz
    g = ir2 * (1 + a * th2)
    lit = nl > 1e-3
    nl = np.clip(nl, 1e-3, 1)
    nv = np.clip(nv, 1e-3, 1)
    nh = np.clip(nh, 0, 1)
    al = rho * rho
    a2 = al * al
    D = a2 / (np.pi * (nh * nh * (a2 - 1) + 1) ** 2)
    g1l = 2 * nl / (nl + np.sqrt(a2 + (1 - a2) * nl * nl))
    g1v = 2 * nv / (nv + np.sqrt(a2 + (1 - a2) * nv * nv))
    Dk = np.where(lit, g * nl, 0)
    Sk = np.where(lit, g * D * g1l * g1v / (4 * nv), 0)
    return Dk.astype(np.float32), Sk.astype(np.float32)


def solve_linear(Dk, Sk, Y, W, ks):
    """Closed-form albedo (and per-texel RGB specular when ks is None). Returns kd (T,3), ks (T,3)."""
    if ks is not None:
        ksv = np.full((Y.shape[0], 3), ks, np.float32)
        R = Y - ksv[:, None, :] * Sk[..., None]
        kd = (W * Dk[..., None] * R).sum(1) / np.maximum((W * Dk[..., None] ** 2).sum(1), 1e-20)
        return np.maximum(kd, 0), ksv
    a = (W * Dk[..., None] ** 2).sum(1)
    b = (W * (Dk * Sk)[..., None]).sum(1)
    c = (W * Sk[..., None] ** 2).sum(1)
    y1 = (W * Dk[..., None] * Y).sum(1)
    y2 = (W * Sk[..., None] * Y).sum(1)
    det = a * c - b * b
    ok = det > 1e-6 * np.maximum(a * c, 1e-30)
    sdet = np.where(ok, det, 1)
    kd = np.where(ok, (c * y1 - b * y2) / sdet, y1 / np.maximum(a, 1e-20))
    ksr = np.where(ok, (a * y2 - b * y1) / sdet, 0)
    neg = ksr < 0
    kd = np.where(neg, y1 / np.maximum(a, 1e-20), kd)
    ksr = np.where(neg, 0, ksr)
    return np.maximum(kd, 0), ksr.astype(np.float32)


def residual(theta, geo, Y, W, a, ks):
    Dk, Sk = bases(theta, geo, a)
    kd, ksr = solve_linear(Dk, Sk, Y, W, ks)
    E = Y - kd[:, None, :] * Dk[..., None] - ksr[:, None, :] * Sk[..., None]
    return E, kd, ksr


LO = np.array([-1.5, -1.5, 0.04], np.float32)
HI = np.array([1.5, 1.5, 1.0], np.float32)


_FAST = None


def _fast_lib():
    """Rust per-texel LM (pipeline/fast, `cargo build --release`), or None -> numpy."""
    global _FAST
    if _FAST is None:
        _FAST = False
        import ctypes
        path = os.environ.get("STRATA_FAST_LIB") or str(Path(__file__).resolve().parent / "fast/target/release/libstrata_fast.so")
        if os.path.exists(path) and os.environ.get("STRATA_NO_FAST") != "1":
            try:
                lib = ctypes.CDLL(path)
                f32p = ctypes.POINTER(ctypes.c_float)
                lib.sf_lm_fit.argtypes = [ctypes.c_size_t, ctypes.c_size_t] + [f32p] * 10 + [ctypes.c_float] * 3 + [ctypes.c_int] + [f32p] * 5
                lib.sf_lm_fit.restype = ctypes.c_int
                _FAST = lib
            except OSError as e:
                log(f"strata-fast library unusable ({e}); using numpy")
    return _FAST or None


def lm_fit(theta, prior, pw, geo, Y, V, a, ks, sigma, iters):
    lib = _fast_lib()
    if lib is None:
        return lm_fit_numpy(theta, prior, pw, geo, Y, V, a, ks, sigma, iters)
    import ctypes
    lt, vt, ht, ir2, th2 = geo
    T, K = Y.shape[0], Y.shape[1]
    c = lambda x: np.ascontiguousarray(x, np.float32)
    ins = [c(theta), c(prior), c(pw), c(lt), c(vt), c(ht), c(ir2), c(th2), c(Y), c(np.broadcast_to(V, Y.shape))]
    th_o, kd_o, ks_o = (np.empty((T, 3), np.float32) for _ in range(3))
    E, info = np.empty((T, K, 3), np.float32), np.empty(T, np.float32)
    ptr = lambda x: x.ctypes.data_as(ctypes.POINTER(ctypes.c_float))
    r = lib.sf_lm_fit(T, K, *[ptr(x) for x in ins], float(a), float("nan") if ks is None else float(ks), float(sigma), int(iters),
                      ptr(th_o), ptr(kd_o), ptr(ks_o), ptr(E), ptr(info))
    if r != 0:
        raise RuntimeError("sf_lm_fit failed (%d)" % r)
    return th_o, kd_o, ks_o, E, info


def lm_fit_numpy(theta, prior, pw, geo, Y, V, a, ks, sigma, iters):
    """Batched LM over (p, q, roughness) per texel with Huber IRLS weights and a Gaussian prior
    (prior: (T,3) centre, pw: (3,) weights = 1 / prior_std^2, in units of sigma^2)."""
    T = theta.shape[0]
    mu = np.full(T, 1e-2, np.float32)
    h = np.float32(1e-3)
    P = (sigma ** 2 * np.asarray(pw, np.float32))[None]
    eye = np.eye(3, dtype=np.float32)[None]
    for _ in range(iters):
        E0, _, _ = residual(theta, geo, Y, V, a, ks)
        Wt = V * np.minimum(1, 2.0 * sigma / np.maximum(np.abs(E0), 1e-12))     # Huber, delta = 2 sigma
        cost0 = (Wt * E0 * E0).sum((1, 2)) + (P * (theta - prior) ** 2).sum(1)
        J = []
        for j in range(3):
            th = theta.copy()
            th[:, j] += h
            Ej, _, _ = residual(th, geo, Y, V, a, ks)
            J.append((E0 - Ej) / h)                                        # d model / d theta_j
        J = np.stack(J, -1)                                                # (T,K,3,3)
        WJ = Wt[..., None] * J
        A = np.einsum("tkci,tkcj->tij", WJ, J) + eye * P[:, :, None]
        b = np.einsum("tkci,tkc->ti", WJ, E0) - P * (theta - prior)
        dA = np.einsum("tii->ti", A)
        Al = A + (mu[:, None] * dA + 1e-12)[:, :, None] * eye
        step = np.linalg.solve(Al.astype(np.float64), b[..., None].astype(np.float64))[..., 0]
        new = np.clip(theta + step.astype(np.float32), LO, HI)
        E1, _, _ = residual(new, geo, Y, V, a, ks)
        cost1 = (Wt * E1 * E1).sum((1, 2)) + (P * (new - prior) ** 2).sum(1)
        acc = cost1 < cost0
        theta = np.where(acc[:, None], new, theta)
        mu = np.where(acc, mu / 3, mu * 4).astype(np.float32)
        info = np.einsum("tkc,tkc->t", Wt, J[..., 2] ** 2) / sigma ** 2     # data information on roughness
    E, kd, ksr = residual(theta, geo, Y, V, a, ks)
    return theta, kd, ksr, E, info


def ps_init(geo, Y, V, a):
    """Near-light Lambertian photometric stereo on the channel sum, robust to specular peaks.
    Returns (theta (T,3), robust cost)."""
    lt, _, _, ir2, th2 = geo
    g = ir2 * (1 + a * th2)
    y = Y.sum(-1)
    V0 = V[..., 0]
    w = V0.copy()
    M = g[..., None] * lt                                                  # y ~ M @ b
    for _ in range(4):
        A = np.einsum("tk,tki,tkj->tij", w, M, M).astype(np.float64) + 1e-20 * np.eye(3)[None]
        rhs = np.einsum("tk,tki,tk->ti", w, M, y).astype(np.float64)
        b = np.linalg.solve(A, rhs[..., None])[..., 0]
        r = y - np.einsum("tki,ti->tk", M, b)
        s = 1.4826 * np.median(np.abs(r[V0 > 0])) + 1e-12
        w = V0 * (r < 2.5 * s) * np.minimum(1, 2.5 * s / np.maximum(np.abs(r), 1e-12))
    n = b / np.maximum(np.linalg.norm(b, axis=1), 1e-20)[:, None]
    n[n[:, 2] < 0.3] = [0, 0, 1]
    theta = np.stack([n[:, 0] / n[:, 2], n[:, 1] / n[:, 2], np.full(len(n), 0.5)], 1).astype(np.float32)
    rel = r / np.maximum(np.abs(y), 1e-12)
    cost = float((np.minimum(np.abs(rel), 0.2) ** 2 * V0).sum())
    return np.clip(theta, LO, HI), cost


def golden(f, lo, hi, n):
    g = (math.sqrt(5) - 1) / 2
    a, b = lo, hi
    c, d = b - g * (b - a), a + g * (b - a)
    fc, fd = f(c), f(d)
    for _ in range(n):
        if fc < fd:
            b, d, fd = d, c, fc
            c = b - g * (b - a)
            fc = f(c)
        else:
            a, c, fc = c, d, fd
            d = a + g * (b - a)
            fd = f(d)
    return (a + b) / 2


def fit_flash(used, rect, valid, plane, mat, free_f0, notes):
    on = [f for f in used if f.get("torch") == 1]
    off = [f for f in used if f.get("torch", 0) == 0]
    period = int((mat.get("torch") or {}).get("period_frames") or 12)
    off_idx = np.array([f["_idx"] for f in off])
    ny, nx = plane.ny, plane.nx
    flashes, fvalid, vframes = [], [], []
    base_level = float((mat.get("torch") or {}).get("level") or 1.0)
    for f in on:
        k = f["_idx"]
        near = off_idx[np.abs(off_idx - k) <= period]
        if len(near) == 0:
            near = off_idx[np.argsort(np.abs(off_idx - k))[:3]]
            if len(near) == 0 or np.abs(near - k).min() > 4 * period:
                continue
        acc = np.zeros((ny, nx, 3), np.float32)
        cnt = np.zeros((ny, nx), np.float32)
        for j in near:
            acc += rect[j] * valid[j][..., None]
            cnt += valid[j]
        amb = acc / np.maximum(cnt, 1)[..., None]
        flashes.append(rect[k] - amb)
        fvalid.append(valid[k] & (cnt > 0))
        lvl = f.get("torch_level")
        rel = lvl / base_level if isinstance(lvl, (int, float)) and base_level > 0 else 1.0
        vframes.append((f, f["_gain"] * (rel if 0.2 < rel < 1.5 else 1.0)))
    if len(flashes) < 8:
        raise NoFlash(f"only {len(flashes)} torch-on frames have torch-off neighbours")
    views = Views([vf[0] for vf in vframes], [vf[1] for vf in vframes])
    Kv = len(flashes)
    log(f"flash fit: {Kv} views")

    def level_data(fct):
        ys, vs = [], []
        for img, v in zip(flashes, fvalid):
            a, b = down(img, v, fct)
            ys.append(a)
            vs.append(b)
        h, w = vs[0].shape
        Y = np.stack(ys, 2).reshape(h * w, Kv, 3)
        V = np.repeat(np.stack(vs, 2).reshape(h * w, Kv)[..., None], 3, 2).astype(np.float32)
        X = plane.texels(w, h).reshape(-1, 3)
        return Y, V, X, (h, w)

    def run(theta, prior, pw, Y, V, X, a, ks, sigma, iters, chunk=12000):
        T = len(X)
        th_out = np.empty_like(theta)
        kd_out = np.empty((T, 3), np.float32)
        ks_out = np.empty((T, 3), np.float32)
        sse, nobs = np.zeros(T, np.float32), np.zeros(T, np.float32)
        info_out = np.zeros(T, np.float32)
        for s in range(0, T, chunk):
            sl = slice(s, s + chunk)
            geo = geometry(X[sl], views, plane)
            th, kd, ksr, E, inf = lm_fit(theta[sl], prior[sl], pw, geo, Y[sl], V[sl], a, ks, sigma, iters)
            th_out[sl], kd_out[sl], ks_out[sl], info_out[sl] = th, kd, ksr, inf
            sse[sl] = (V[sl] * E * E).sum((1, 2))
            nobs[sl] = V[sl].sum((1, 2))
        return th_out, kd_out, ks_out, sse, nobs, info_out

    def smooth_rough(theta, info, shp, fct):
        """Roughness is only measured where some view sees the specular lobe: blend every texel with
        an information-weighted neighbourhood mean (sigma ROUGH_SMOOTH_M) in proportion to how
        weakly its own data constrain it."""
        r = theta[:, 2].reshape(shp)
        inf = np.maximum(info.reshape(shp), 0).astype(np.float32)
        sig = max(1.0, ROUGH_SMOOTH_M / (plane.texel * fct))
        nc = cv2.GaussianBlur(r * inf, (0, 0), sig) / np.maximum(cv2.GaussianBlur(inf, (0, 0), sig), 1e-20)
        k = 0.25 * float(np.median(inf[inf > 0])) if (inf > 0).any() else 1.0
        theta = theta.copy()
        theta[:, 2] = np.clip(((inf * r + k * nc) / (inf + k)).reshape(-1), LO[2], HI[2])
        return theta

    # coarsest level: initialisation + global torch parameters
    Y, V, X, shp = level_data(LEVELS[0])
    geo = geometry(X, views, plane)
    a_fall = golden(lambda a: ps_init(geo, Y, V, a)[1], -1.2, 0.8, 18)
    theta0, _ = ps_init(geo, Y, V, a_fall)
    E, kd, _ = residual(theta0, geo, Y, V, a_fall, 0.0)
    sigma = float(1.4826 * np.median(np.abs(E[V > 0]))) + 1e-12
    kd_med = float(np.median(kd[V[:, :, 0].sum(1) > MIN_OBS]))
    zero = np.zeros(3, np.float32)

    def cost_I0(logI0):
        _, _, _, sse, _, _ = run(theta0, theta0, zero, Y, V, X, a_fall, F0_DIELECTRIC * math.exp(logI0), sigma, 8)
        return float(sse.sum())
    lo, hi = math.log(np.pi * kd_med / 1.0), math.log(np.pi * kd_med / 0.02)
    logI0 = golden(cost_I0, lo, hi, 16)
    I0 = math.exp(logI0)
    if min(abs(logI0 - lo), abs(logI0 - hi)) < 0.05:
        notes.append("torch intensity I0 hit its search bound; absolute albedo/roughness may be off")
    log(f"globals: falloff a = {a_fall:.3f}, I0 = {I0:.4g}")
    ks = None if free_f0 else F0_DIELECTRIC * I0
    theta, kd, ksr, sse, nobs, info = run(theta0, theta0, zero, Y, V, X, a_fall, ks, sigma, 12)
    theta = smooth_rough(theta, info, shp, LEVELS[0])

    # finer levels, each regularised toward the previous one (roughness strongly: it is only
    # constrained where a view sees the specular lobe, so it is effectively estimated coarse)
    pw = np.array([1 / 0.4 ** 2, 1 / 0.4 ** 2, 1 / 0.08 ** 2], np.float32)
    for fct in LEVELS[1:]:
        prev = theta.reshape(shp[0], shp[1], 3)
        Y, V, X, shp = level_data(fct)
        th0 = cv2.resize(prev, (shp[1], shp[0]), interpolation=cv2.INTER_LINEAR).reshape(-1, 3)
        theta, kd, ksr, sse, nobs, info = run(th0, th0.copy(), pw, Y, V, X, a_fall, ks, sigma, 8 if fct > 1 else 6)
        theta = smooth_rough(theta, info, shp, fct)
        good = nobs > 0
        sigma = float(np.median(np.sqrt(sse[good] / nobs[good]))) + 1e-12
        log(f"level x{fct}: {shp[1]}x{shp[0]} rmse {math.sqrt(sse.sum() / max(nobs.sum(), 1)):.3e}")

    h, w = shp
    nview = (nobs / 3).reshape(h, w)
    rms_t = np.sqrt(sse / np.maximum(nobs, 1)).reshape(h, w)
    enough = nview >= MIN_OBS
    ok = enough & (rms_t < 6 * np.median(rms_t[enough])) if enough.any() else enough
    nbad = int((~ok).sum())
    if nbad:
        notes.append(f"{nbad} texels ({100 * nbad / ok.size:.1f} %) had too few views or a poor fit; filled from neighbours")
    theta = theta.reshape(h, w, 3)
    alb = (kd * np.pi / I0).reshape(h, w, 3)
    spec = (ksr / I0).reshape(h, w, 3) if free_f0 else None
    theta = np.dstack([fill_holes(theta[..., c], ok) for c in range(3)])
    alb = fill_holes(alb, ok)
    if spec is not None:
        spec = fill_holes(spec, ok)
    ymean = float(np.mean([fl[v].mean() for fl, v in zip(flashes, fvalid)]))
    rmse = math.sqrt(sse.sum() / max(nobs.sum(), 1))
    info = {"views_used": Kv, "rmse": rmse, "rmse_rel": rmse / max(ymean, 1e-12), "torch_I0": I0,
            "torch_falloff": {"model": "1 + a*theta^2 (theta = angle off the camera axis, rad)", "a": a_fall},
            "f0": None if free_f0 else F0_DIELECTRIC}
    notes.append(f"torch treated as co-located with the camera (offset {TORCH_OFFSET_CAM.tolist()} m); "
                 "Fresnel taken as F0 (light ~ view direction)")
    return alb.astype(np.float32), theta.astype(np.float32), spec, info, ok


# ----------------------------------------------------------------------------- orientation

def grain_estimate(alb, ok):
    """Global structure tensor of log luminance -> (grain angle in the (u, v) plane, degrees in
    (-90, 90], coherence)."""
    lum = np.log(np.maximum(alb @ LUMA, 1e-4)).astype(np.float32)
    lum = cv2.GaussianBlur(fill_holes(lum, ok), (0, 0), 1.0)
    gx = cv2.Sobel(lum, cv2.CV_32F, 1, 0, ksize=3)
    gy = cv2.Sobel(lum, cv2.CV_32F, 0, 1, ksize=3)
    m = cv2.erode(ok.astype(np.uint8), np.ones((5, 5), np.uint8)) > 0
    jxx, jyy, jxy = (gx * gx)[m].sum(), (gy * gy)[m].sum(), (gx * gy)[m].sum()
    coh = float(math.sqrt((jxx - jyy) ** 2 + 4 * jxy ** 2) / max(jxx + jyy, 1e-12))
    tg = 0.5 * math.atan2(2 * jxy, jxx - jyy)           # dominant gradient, image axes (x right, y down)
    ti = tg + math.pi / 2                               # grain runs across the gradient
    ang = math.degrees(math.atan2(-math.sin(ti), math.cos(ti)))      # image y down -> v up
    ang = (ang + 90) % 180 - 90
    if ang == -90:
        ang = 90.0
    return ang, coh


def rotate_maps(maps, ok, ang):
    """Turn all maps so the direction at `ang` degrees from u (toward v) becomes texture +X.
    Slopes (p, q) are re-expressed in the new tangent frame (T' = grain, B' = n x T').
    Returns maps, ok, fraction of the side that is still fully covered."""
    c, s = math.cos(math.radians(ang)), math.sin(math.radians(ang))
    out = {}
    if abs(ang) < 0.5:
        return dict(maps), ok, 1.0
    if abs(abs(ang) - 90) < 0.5:
        turns = -1 if ang > 0 else 1                     # +90: clockwise turn (np.rot90 k=-1)
        c, s = 0.0, (1.0 if ang > 0 else -1.0)
        rot = lambda m: np.ascontiguousarray(np.rot90(m, turns))      # noqa: E731
        okr = rot(ok)
        frac = 1.0
    else:
        h, w = ok.shape
        cx, cy = (w - 1) / 2, (h - 1) / 2
        M = np.array([[c, s, cx - c * cx - s * cy], [-s, c, cy + s * cx - c * cy]])
        fl = cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP

        def rot(m):
            return cv2.warpAffine(m.astype(np.float32), M, (w, h), flags=fl, borderMode=cv2.BORDER_REFLECT)
        okr = cv2.warpAffine(ok.astype(np.float32), M, (w, h), flags=fl, borderValue=0) > 0.999
        frac = 1.0 / (abs(c) + abs(s))
    for name, m in maps.items():
        if name not in ("p", "q"):
            out[name] = rot(m)
    p, q = rot(maps["p"]), rot(maps["q"])
    out["p"], out["q"] = c * p + s * q, -s * p + c * q
    return out, okr, frac


# ----------------------------------------------------------------------------- tiling + height

def seam_profile(lum, axis):
    """Relative darkening of each row (axis=0) or column (axis=1) against its surroundings."""
    prof = np.median(lum, axis=1 - axis)
    n = len(prof)
    k = 15
    pad = np.pad(prof, k, mode="reflect")
    base = np.array([np.median(pad[i:i + 2 * k + 1]) for i in range(n)])
    return np.clip(1 - prof / np.maximum(base, 1e-6), 0, 1)


def seam_period(dip):
    """Positions of seams (local maxima of dip > SEAM_DIP) and their period if regular."""
    pk = [i for i in range(1, len(dip) - 1) if dip[i] > SEAM_DIP and dip[i] >= dip[i - 1] and dip[i] > dip[i + 1]]
    merged = []
    for i in pk:
        if merged and i - merged[-1] < 6:
            if dip[i] > dip[merged[-1]]:
                merged[-1] = i
        else:
            merged.append(i)
    pk = merged
    if len(pk) < 2:
        return pk, None
    d = np.diff(pk)
    per0 = float(np.min(d))
    m = np.round(d / per0)
    if per0 < 10 or np.any(np.abs(d - m * per0) > 0.12 * per0):
        return pk, None
    idx = np.concatenate([[0], np.cumsum(m)])
    per = float(np.polyfit(idx, pk, 1)[0])            # sub-texel period from all seams
    return pk, per


def axis_span(N, avail, crop, dip):
    """Choose (start, tile, overlap) along one axis inside the centred `avail` texels."""
    lo = (N - avail) // 2
    nt = max(8, int(round(crop * N)))
    ov = max(4, nt // 6)
    nt = min(nt, avail - ov)
    info = {}
    pk, per = seam_period(dip[lo:lo + avail])
    if pk:
        info = {"count": len(pk), "period_m": None, "whole_periods": False}
    if per:
        k = int(round(nt / per))
        while k >= 1 and int(round(k * per)) + ov > avail:
            k -= 1
        if k >= 1:
            nt = int(round(k * per))
            info.update(period_px=per, whole_periods=True, periods=k)
    # place both overlap bands where seams are weakest, preferring the centre
    free = avail - nt - ov
    cs = np.concatenate([[0], np.cumsum(dip[lo:lo + avail])])
    best, start = None, lo + free // 2
    for c in range(0, free + 1):
        sc = (cs[c + ov] - cs[c]) + (cs[c + nt + ov] - cs[c + nt]) + 1e-4 * abs(c - free / 2)
        if best is None or sc < best:
            best, start = sc, lo + c
    return start, nt, ov, info


def tile_axis(m, ov, nt, axis, sigma):
    """Make m periodic along axis with an overlap cross-fade. m has nt + ov samples on that axis."""
    lp = cv2.GaussianBlur(m.astype(np.float32), (0, 0), sigma)
    m, lp = np.moveaxis(m, axis, 0), np.moveaxis(lp, axis, 0)
    w = np.linspace(0, 1, ov + 2)[1:-1]
    w = (w * w * (3 - 2 * w)).reshape((ov,) + (1,) * (m.ndim - 1))
    a, b = m[:ov], m[nt:nt + ov]
    la, lb = lp[:ov], lp[nt:nt + ov]
    out = m[:nt].copy()
    out[:ov] = w * la + (1 - w) * lb + (w * (a - la) + (1 - w) * (b - lb)) / np.sqrt(w * w + (1 - w) ** 2)
    return np.moveaxis(out, 0, axis)


def make_tile(maps, crop, frac, texel):
    """Crop + cross-fade every map into a periodic tile. Returns tiled maps and a layout dict."""
    ny, nx = maps["albedo"].shape[:2]
    lum = maps["albedo"] @ LUMA
    ry, cx = axis_span(ny, int(frac * ny), crop, seam_profile(lum, 0)), axis_span(nx, int(frac * nx), crop, seam_profile(lum, 1))
    (r0, th, ovy, sy), (c0, tw, ovx, sx) = ry, cx
    res = {}
    for k, m in maps.items():
        m = m[r0:r0 + th + ovy, c0:c0 + tw + ovx].astype(np.float32)
        m = tile_axis(m, ovx, tw, 1, 8)
        res[k] = tile_axis(m, ovy, th, 0, 8)
    seams = {}
    for name, s in (("along_x", sy), ("along_y", sx)):      # seams parallel to X show up in the row profile
        if s:
            if s.get("period_px"):
                s["period_m"] = s.pop("period_px") * texel
            seams[name] = s
    return res, {"row0": r0, "col0": c0, "h": th, "w": tw, "overlap": [ovx, ovy], "seams": seams}


def frankot_chellappa(p, q, texel):
    """Height (m) from tangent slopes: n ~ (-dz/dx, -dz/dy, 1) => dz/dx = -p, dz/dy = -q; cols = +x,
    rows = -y."""
    gx = -p * texel
    gy = q * texel
    ny, nx = p.shape
    wx = 2 * np.pi * np.fft.fftfreq(nx)[None, :]
    wy = 2 * np.pi * np.fft.fftfreq(ny)[:, None]
    den = wx ** 2 + wy ** 2
    den[0, 0] = 1
    Z = (-1j * wx * np.fft.fft2(gx) - 1j * wy * np.fft.fft2(gy)) / den
    Z[0, 0] = 0
    return np.real(np.fft.ifft2(Z))


def preview(albedo, nt, rough):
    """2x2 tiling lit by a directional light from the upper left plus a little ambient."""
    a = np.tile(albedo, (2, 2, 1))
    n = np.tile(nt, (2, 2, 1))
    r = np.tile(rough, (2, 2))
    l = unit(np.array([-0.45, 0.45, 0.77]))
    v = np.array([0, 0, 1.0])
    h = unit(l + v)
    nl = np.clip(n @ l, 0, 1)
    nh = np.clip(n @ h, 0, 1)
    nv = np.clip(n @ v, 1e-3, 1)
    a2 = (r * r) ** 2
    D = a2 / (np.pi * (nh * nh * (a2 - 1) + 1) ** 2)
    spec = F0_DIELECTRIC * D / (4 * nv * np.maximum(nl, 1e-3)) * (nl > 0)
    img = (a / np.pi + spec[..., None]) * nl[..., None] * 2.6 + 0.08 * a
    return (linear_to_srgb(img) * 255 + 0.5).astype(np.uint8)


# ----------------------------------------------------------------------------- main entry

def process(asset_dir, out_dir, texel_mm=0.5, free_f0=False, crop=0.8, align_frames=True, debug=False,
            max_views=96):
    """Asset folder or zip -> OUT/material/*. Returns the material_out.json dict."""
    t_start = time.time()
    out = Path(out_dir) / "material"
    out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory() as tmp:
        root = load_asset(asset_dir, tmp)
        mat = json.loads((root / "material.json").read_text())
        frames = read_frames(root)
        video = root / "stream/rgb.mov"
        notes = []
        texel = texel_mm / 1000.0
        # relocalizing frames are tracked fine (ARKit still looking for the project's room); the sample square was
        # marked before recording, so use the first stretch before any world-frame jump (ingest.track_segments)
        from ingest import track_segments
        segs = track_segments([f for f in frames if not f.get("torch_settling")],
                              lambda f: f.get("track", "normal"), lambda f: f.get("t", 0.0))
        usable = segs[0] if segs else []
        if len(segs) > 1:
            notes.append("tracking switched between relocalizing and normal: used the %d frames before the first "
                          "world-frame jump" % len(usable))
        cams = np.stack([f["_c2w"][:3, 3] for f in usable]) if usable else np.zeros((1, 3))
        plane = Plane(mat["plane"], texel, cams)

        def covers(f):
            H = plane.homography(f["_c2w"], f["K"])
            c = np.array([[0, 0, 1], [plane.nx, 0, 1], [0, plane.ny, 1], [plane.nx, plane.ny, 1],
                          [plane.nx / 2, plane.ny / 2, 1]], float) @ H.T
            if (c[:, 2] <= 0).any():
                return False
            c = c[:, :2] / c[:, 2:]
            return 0 <= c[4, 0] < f["w"] and 0 <= c[4, 1] < f["h"]
        usable = [f for f in usable if covers(f)]
        torch_ok = (mat.get("torch") or {}).get("ok", True)
        on = [f for f in usable if f.get("torch") == 1]
        off = [f for f in usable if f.get("torch", 0) == 0]
        mode = "flash" if (torch_ok and len(on) >= 8 and len(off) >= 2) else "ambient"
        if mode == "ambient":
            notes.append("ambient mode (" + ("torch.ok is false" if not torch_ok else
                         f"too few torch on/off frames: {len(on)} on, {len(off)} off") +
                         "): albedo = median of rectified frames, relative scale only; normal flat, roughness 0.5")
            used = usable
        else:
            if len(on) > max_views:
                on = [on[k] for k in np.linspace(0, len(on) - 1, max_views).round().astype(int)]
            used = on + off
        if not used:
            raise RuntimeError("no usable frames (none tracked, settled and covering the sample)")
        log(f"{len(frames)} frames, {len(used)} used ({mode}); texture {plane.nx}x{plane.ny} @ {texel_mm} mm")

        # exposure normalisation (exposure is meant to be locked; then this is a no-op)
        ei = [f.get("exp", 0) * f.get("iso", 0) for f in used]
        ref_ei = np.median([e for e in ei if e > 0]) if any(e > 0 for e in ei) else 0
        for f, e in zip(used, ei):
            f["_gain"] = ref_ei / e if (ref_ei > 0 and e > 0) else 1.0
        if any(abs(f["_gain"] - 1) > 0.02 for f in used):
            notes.append("exposure varied between frames; normalised by exp*iso")

        # pass 1: rectify with the logged poses; align; pass 2: rectify once with the correction
        Hs = {f["_idx"]: plane.homography(f["_c2w"], f["K"]) for f in used}
        rect, valid = {}, {}
        for k, img in decode(video, Hs.keys()):
            rect[k], valid[k] = rectify(img, Hs[k], plane)
        used = [f for f in used if f["_idx"] in rect and valid[f["_idx"]].mean() > 0.15]
        n_dropped = 0
        if align_frames and len(used) >= 3:
            ids = [f["_idx"] for f in used]
            feats = [hp_image(rect[k], valid[k]) for k in ids]
            warps, ok, reliable = align(feats, [valid[k] for k in ids], max_shift=12e-3 / texel)
            n_dropped = int((~ok).sum())
            if not reliable:
                notes.append("image registration unreliable (low texture?); logged poses used as they are")
            log(f"aligned {ok.sum()}/{len(ok)} frames (reliable={reliable}); median |correction| "
                f"{np.median([np.hypot(*w[:2, 2]) for w in warps]) * texel_mm:.2f} mm")
            Wd = dict(zip(ids, warps))
            used = [f for f, o in zip(used, ok) if o]
            Hs = {f["_idx"]: Hs[f["_idx"]] @ Wd[f["_idx"]] for f in used}
            rect, valid = {}, {}
            for k, img in decode(video, Hs.keys()):
                rect[k], valid[k] = rectify(img, Hs[k], plane)
            used = [f for f in used if f["_idx"] in rect]
        if n_dropped:
            notes.append(f"{n_dropped} frames dropped: registration failed")
        for f in used:
            rect[f["_idx"]] *= f["_gain"]
        if not used:
            raise RuntimeError("no frames left after registration")
        if mode == "flash":
            on_left = sum(1 for f in used if f.get("torch") == 1)
            if on_left < 8 or on_left == len(used):
                mode = "ambient"
                notes.append("ambient mode: too few torch on/off frames survived registration")

        res = {"label": mat.get("label", ""), "applies_to": mat.get("applies_to", ""), "texel_mm": texel_mm,
               "mode": mode}
        ny, nx = plane.ny, plane.nx
        if mode == "flash":
            try:
                alb, theta, spec, info, ok_tex = fit_flash(used, rect, valid, plane, mat, free_f0, notes)
                res.update(info)
            except NoFlash as e:
                mode = res["mode"] = "ambient"
                notes.append(f"ambient mode: {e}")
        if mode == "ambient":
            stack = np.stack([np.where(valid[f["_idx"]][..., None], rect[f["_idx"]], np.nan) for f in used])
            alb = np.nanmedian(stack, 0)
            ok_tex = np.isfinite(stack[..., 0]).sum(0) >= 1
            del stack
            alb = fill_holes(np.nan_to_num(alb).astype(np.float32), ok_tex)
            theta = np.zeros((ny, nx, 3), np.float32)
            theta[..., 2] = 0.5
            spec = None
            res.update(views_used=len(used), rmse=None, torch_I0=None, torch_falloff=None)
        del rect, valid

        # albedo scale
        lum = alb @ LUMA
        p99 = float(np.percentile(lum[ok_tex], 99)) if ok_tex.any() else 1.0
        scale = AMBIENT_TARGET_P99 / max(p99, 1e-12) if mode == "ambient" else min(1.0, 0.9 / max(p99, 1e-12))
        alb = np.clip(alb * scale, 0, 1)
        if spec is not None:
            spec = np.clip(spec * scale, 0, 1)
        res["albedo_scale"] = scale
        if mode == "flash":
            notes.append(f"albedo is absolute only through the F0 = {F0_DIELECTRIC} assumption (no colour reference); "
                         "relative colour is kept" if not free_f0 else
                         "--free-f0: absolute scale of albedo and F0 rests on I0 from the fixed-F0 search; "
                         "specular.png = F0 (RGB) sRGB-encoded, times albedo_scale")

        # mean tilt -> 0 (the plane normal from the phone is only approximately right)
        p, q, rough = theta[..., 0], theta[..., 1], theta[..., 2]
        tilt = (float(np.mean(p[ok_tex])), float(np.mean(q[ok_tex]))) if ok_tex.any() else (0.0, 0.0)
        p, q = p - tilt[0], q - tilt[1]
        res["mean_tilt_removed_deg"] = [math.degrees(math.atan(t)) for t in tilt]
        full = {"albedo": alb, "p": p, "q": q, "rough": rough}
        if spec is not None:
            full["spec"] = spec

        # grain orientation -> texture X
        ga = str(mat.get("grain_axis") or "none").lower()
        est_ang, coh = grain_estimate(alb, ok_tex)
        if ga in ("u", "v"):
            ang, src = (0.0 if ga == "u" else 90.0), "user"
        elif coh > GRAIN_COHERENCE:
            ang, src = est_ang, "estimated"
            for snap in (-90.0, 0.0, 90.0):
                if abs(ang - snap) < 3:
                    ang = 90.0 if snap == -90 else snap
        else:
            ang, src = 0.0, "none"
        maps, ok_rot, frac = rotate_maps(full, ok_tex, ang)
        res.update(grain_axis_used=("none" if src == "none" else "u" if abs(ang) < 0.5 else "v" if abs(ang - 90) < 0.5 else f"{ang:.1f}deg from u"),
                   grain_source=src, grain_angle_deg=ang, coherence=coh, grain_estimated_deg=est_ang)
        if src == "estimated":
            notes.append(f"grain estimated at {est_ang:.1f} deg from u (coherence {coh:.2f}); maps turned so it runs along X")
        if frac < 1:
            notes.append(f"non-axis grain: tile limited to the {frac * 100:.0f}% of the side inside the turned sample")

        tiled, lay = make_tile(maps, crop, frac, texel)
        if lay["seams"]:
            for name, s in lay["seams"].items():
                if s.get("whole_periods"):
                    notes.append(f"{s['count']} seams {name.replace('_', ' ')} every {s['period_m'] * 1000:.1f} mm: "
                                 f"tile = {s['periods']} periods so they continue across the wrap")
                else:
                    notes.append(f"{s['count']} seams {name.replace('_', ' ')} are not regular; overlap bands placed "
                                 "between them (tile size not matched to a period)")
        tp, tq = tiled["p"], tiled["q"]
        nt = unit(np.stack([tp, tq, np.ones_like(tp)], -1))
        talb = np.clip(tiled["albedo"], 0, 1)
        trough = np.clip(tiled["rough"], 0, 1)
        height = frankot_chellappa(tp - tp.mean(), tq - tq.mean(), texel)
        hmin, hmax = float(height.min()), float(height.max())

        cv2.imwrite(str(out / "albedo.png"), (linear_to_srgb(talb)[..., ::-1] * 255 + 0.5).astype(np.uint8))
        cv2.imwrite(str(out / "normal.png"), ((nt * 0.5 + 0.5)[..., ::-1] * 65535 + 0.5).astype(np.uint16))
        cv2.imwrite(str(out / "roughness.png"), (trough * 65535 + 0.5).astype(np.uint16))
        cv2.imwrite(str(out / "height.png"),
                    ((height - hmin) / max(hmax - hmin, 1e-12) * 65535 + 0.5).astype(np.uint16))
        files = ["albedo.png", "normal.png", "roughness.png", "height.png", "preview.png"]
        if spec is not None:
            cv2.imwrite(str(out / "specular.png"),
                        (linear_to_srgb(np.clip(tiled["spec"], 0, 1))[..., ::-1] * 255 + 0.5).astype(np.uint8))
            files.append("specular.png")
        cv2.imwrite(str(out / "preview.png"), preview(talb, nt, trough)[..., ::-1])
        if debug:     # untiled maps in the plane's own (u, v) frame, before orientation
            np.savez_compressed(out / "full_maps.npz", albedo=alb, p=p, q=q, roughness=rough, ok=ok_tex)
            files.append("full_maps.npz")

        res.update({
            "size_m": [lay["w"] * texel, lay["h"] * texel],
            "tile_px": [lay["w"], lay["h"]],
            "height_min_m": hmin, "height_max_m": hmax,
            "roughness_convention": "perceptual (Blender/glTF), GGX alpha = roughness^2",
            "normal_convention": "OpenGL (+Y up), 16-bit; tangent = grain direction (plane u when grain_angle_deg = 0), "
                                 "bitangent = n x tangent",
            "files": files,
            "plane": {"origin_is_centre": PLANE_ORIGIN_IS_CENTRE, "normal": plane.n.tolist(), "u": plane.u.tolist(),
                      "v": plane.v.tolist()},
            "crop": crop, "tile_layout": lay,
            "runtime_s": round(time.time() - t_start, 1),
        })
        notes.append("plane.origin is taken as the centre of the sample square")
        notes.append("linearisation uses the inverse sRGB curve; the device tone curve is not modelled")
        notes.append("tiling: crop + cross-faded overlap bands; height integrated from the tiled normals (periodic)")
        res["notes"] = notes
        (out / "material_out.json").write_text(json.dumps(res, indent=1, default=float))
        log(f"wrote {out} ({res['runtime_s']} s)")
        return res


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("asset", help="material asset folder or .zip")
    ap.add_argument("-o", "--out", required=True)
    ap.add_argument("--texel-mm", type=float, default=0.5)
    ap.add_argument("--free-f0", action="store_true", help="fit RGB F0 per texel (metals); writes specular.png")
    ap.add_argument("--crop", type=float, default=0.8, help="central fraction used for the tile")
    ap.add_argument("--no-align", action="store_true", help="trust the poses (skip ECC registration)")
    ap.add_argument("--debug", action="store_true", help="also write full_maps.npz (untiled maps, plane frame)")
    a = ap.parse_args()
    r = process(a.asset, a.out, texel_mm=a.texel_mm, free_f0=a.free_f0, crop=a.crop,
                align_frames=not a.no_align, debug=a.debug)
    print(json.dumps({k: r.get(k) for k in ("mode", "views_used", "rmse", "torch_I0", "size_m", "albedo_scale",
                                            "grain_axis_used", "grain_source", "coherence")}))


if __name__ == "__main__":
    main()
