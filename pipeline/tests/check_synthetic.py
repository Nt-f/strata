#!/usr/bin/env python3
"""Compare ingest's solved poses with the synthetic bundle's ground truth.

    check_synthetic.py SYN_DIR INGEST_OUT
Prints camera-centre error (after a best-fit similarity) of: the drifted ARKit poses vs truth,
and ingest's solved poses vs truth. The second must be much smaller.
"""
import json, sys
from pathlib import Path
import numpy as np

def umeyama(src, dst):
    ms, md = src.mean(0), dst.mean(0)
    a, b = src - ms, dst - md
    U, S, Vt = np.linalg.svd(b.T @ a / len(src))
    D = np.eye(3); D[2, 2] = np.sign(np.linalg.det(U @ Vt))
    R = U @ D @ Vt
    s = np.trace(np.diag(S) @ D) / a.var(0).sum()
    return lambda x: s * x @ R.T + (md - s * R @ ms)

syn, out = Path(sys.argv[1]), Path(sys.argv[2])
truth = {int(k): np.array(v).reshape(4, 4) for k, v in json.loads((syn / "truth.json").read_text()).items()}
z = np.load(out / "solve.npz")
names, poses = list(z["names"]), z["poses"]
if (syn / "pro").exists():
    # unposed: check metric scale and gravity directly (no best-fit scale allowed)
    idx = [(k, int(n[2:8])) for k, n in enumerate(names) if n.startswith("p_")]
    T = np.array([truth[i][:3, 3] for _, i in idx]); S = np.array([poses[k][:3, 3] for k, _ in idx])
    dT = np.linalg.norm(T[:, None] - T[None], axis=2); dS = np.linalg.norm(S[:, None] - S[None], axis=2)
    m = dT > 0.3
    print(f"pro/unposed: metric scale error {100 * (np.median(dS[m] / dT[m]) - 1):+.2f} %  (n={len(idx)})")
    upT = np.array([truth[i][:3, 1] for _, i in idx]); upS = np.array([-poses[k][:3, 1] for k, _ in idx])   # ARKit +Y vs cv -Y
    ang = np.degrees(np.arccos(np.clip([np.mean(upT[:, 1]), np.mean(upS[:, 1])], -1, 1)))
    print(f"pro/unposed: mean camera-up tilt from world up: truth {ang[0]:.2f} deg, solve {ang[1]:.2f} deg")
    sys.exit()
frames = {json.loads(l)["i"]: np.array(json.loads(l)["pose"]).reshape(4, 4) for l in (syn / "stream/frames.jsonl").read_text().splitlines() if l}
idx = [(k, int(n[2:8])) for k, n in enumerate(names) if n.startswith("s_")]
T = np.array([truth[i][:3, 3] for _, i in idx])
A = np.array([frames[i][:3, 3] for _, i in idx])
S = np.array([poses[k][:3, 3] for k, _ in idx])
for label, X in (("ARKit (drifted)", A), ("ingest solve   ", S)):
    e = np.linalg.norm(umeyama(X, T)(X) - T, axis=1) * 100
    print(f"{label}: centre error vs truth  median {np.median(e):6.2f} cm   p90 {np.percentile(e, 90):6.2f} cm   max {e.max():6.2f} cm   (n={len(e)})")
