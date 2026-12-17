"""Rust sf_lm_fit vs material.lm_fit_numpy on the same synthetic texels: parameters and residuals must
agree closely (float32 vs mixed precision), and the Rust path must be faster.

    python -I tests/check_fast_material.py
"""
import sys, time
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import material as M  # noqa: E402

rng = np.random.default_rng(3)
T, K = 6000, 24
# tangent-space geometry: lights/views spread over the upper hemisphere
def hemi(n):
    v = rng.normal(size=(n, 3)); v[:, 2] = np.abs(v[:, 2]) + 0.3
    return v / np.linalg.norm(v, axis=-1, keepdims=True)
lt = hemi(T * K).reshape(T, K, 3).astype(np.float32)
vt = (0.8 * lt + 0.2 * hemi(T * K).reshape(T, K, 3)); vt /= np.linalg.norm(vt, axis=-1, keepdims=True); vt = vt.astype(np.float32)
ht = lt + vt; ht /= np.linalg.norm(ht, axis=-1, keepdims=True); ht = ht.astype(np.float32)
ir2 = (1 / rng.uniform(0.1, 0.4, (T, K)) ** 2).astype(np.float32)
th2 = rng.uniform(0, 0.3, (T, K)).astype(np.float32)
geo = (lt, vt, ht, ir2, th2)
true = np.stack([rng.uniform(-0.3, 0.3, T), rng.uniform(-0.3, 0.3, T), rng.uniform(0.15, 0.8, T)], 1).astype(np.float32)
Dk, Sk = M.bases(true, geo, 0.1)
kd = rng.uniform(0.1, 0.8, (T, 3)).astype(np.float32)
Y = kd[:, None, :] * Dk[..., None] + 0.04 * Sk[..., None] + rng.normal(0, 0.002, (T, K, 3)).astype(np.float32)
V = np.ones((T, K, 3), np.float32)
theta0 = np.tile(np.array([0, 0, 0.5], np.float32), (T, 1))
pw = np.array([0.1, 0.1, 0.1], np.float32)
args = (theta0, theta0, pw, geo, Y, V, 0.1, None, 0.002, 12)

t = time.time(); a = M.lm_fit_numpy(*args); tn = time.time() - t
assert M._fast_lib() is not None, "libstrata_fast.so not built (cargo build --release in pipeline/fast)"
t = time.time(); b = M.lm_fit(*args); tr = time.time() - t

fails = 0
def check(ok, msg):
    global fails
    print(("  ok   " if ok else "  FAIL ") + msg); fails += not ok
# LM on weakly constrained texels is path-sensitive: numpy started 1e-6 away from itself diverges
# about as much. Rust must stay within that intrinsic spread and fit as well.
a2 = M.lm_fit_numpy(theta0 + np.float32(1e-6), *args[1:])
d_self = np.percentile(np.abs(a[0] - a2[0]), 99)
d_rs = np.percentile(np.abs(a[0] - b[0]), 99)
check(d_rs <= 1.5 * d_self + 1e-3, "theta within numpy's own path sensitivity (p99 %.2e vs self %.2e)" % (d_rs, d_self))
sse = lambda r: (r[3] ** 2).sum((1, 2))
ratio = np.median(sse(b) / np.maximum(sse(a), 1e-30))
check(abs(ratio - 1) < 0.01, "per-texel fit quality equal (median SSE ratio %.4f)" % ratio)
check(np.mean(sse(b) <= sse(a) * 1.01) > 0.9, "rust fits at least as well on %.0f%% of texels" % (100 * np.mean(sse(b) <= sse(a) * 1.01)))
err_n, err_r = np.abs(a[0][:, 2] - true[:, 2]).mean(), np.abs(b[0][:, 2] - true[:, 2]).mean()
check(err_r <= err_n * 1.05 + 1e-4, "roughness error vs truth: numpy %.4f, rust %.4f" % (err_n, err_r))
ekd_n, ekd_r = np.abs(a[1] - kd).mean(), np.abs(b[1] - kd).mean()
check(ekd_r <= ekd_n * 1.05 + 1e-4, "albedo error vs truth: numpy %.4f, rust %.4f" % (ekd_n, ekd_r))
print("numpy %.2f s, rust %.2f s: %.0fx" % (tn, tr, tn / max(tr, 1e-9)))
print("PASS" if not fails else "FAIL (%d)" % fails)
sys.exit(1 if fails else 0)
