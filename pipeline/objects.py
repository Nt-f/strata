"""Objects from scans: cut an object out of a LiDAR scene mesh around a seed point, and place an
Object Capture model in the room by registering it to that cut-out.

    objects.py extract MESH.ply --seed X Y Z            -> upright box (JSON) of the object at the seed
    objects.py register MODEL.obj MESH.ply --seed X Y Z  -> 4x4 model->world (JSON) + fit quality

World = ARKit (+Y up, metres). Boxes follow docs/FORMAT.md "Upright boxes":
{center, size [w, h, d], yaw, supportY}, local x = (cos yaw, 0, -sin yaw), local z = (sin yaw, 0, cos yaw).

Extraction (the phone only saves where you aimed; the LiDAR mesh is ~2-5 cm and has no object labels):
  1. points = mesh vertices + triangle centroids within `radius` (horizontal) of the seed
  2. support = the highest horizontal surface under the seed (table top, else the floor); drop it
  3. room planes (walls, big furniture faces that run well past the radius) are dropped
  4. flood fill 2 cm voxels (26-neighbourhood) from the voxel nearest the seed -> the object
  5. upright box: min-area rectangle of the cluster in XZ, height from the support to the 99.5th pct top

Registration (Object Capture models are metric and gravity-up, but in their own frame, at an
arbitrary turn and position): yaw sweep (5 deg) of the centred model against the cluster, scored by
trimmed nearest-neighbour distance, then ICP restricted to yaw + translation. Bottom of the model
is held on the support surface.
"""
import argparse, json, math, sys
from pathlib import Path

import numpy as np

VOXEL = 0.02
SUPPORT_CLEAR = 0.03           # points this close above the support belong to it (LiDAR noise ~1 cm)
PLANE_TOL = 0.025


# ---------------------------------------------------------------- I/O

def read_ply(path):
    """Binary little-endian PLY, float xyz vertices + int/uint vertex_indices lists (MeshExporter)."""
    data = Path(path).read_bytes()
    end = data.index(b"end_header\n") + len(b"end_header\n")
    header = data[:end].decode("ascii", "replace").splitlines()
    nv = nf = 0
    vprops, flist = [], None
    cur = None
    for ln in header:
        p = ln.split()
        if p[:2] == ["element", "vertex"]:
            nv, cur = int(p[2]), "v"
        elif p[:2] == ["element", "face"]:
            nf, cur = int(p[2]), "f"
        elif p and p[0] == "property":
            if cur == "v":
                vprops.append(p[1])
            elif cur == "f" and p[1] == "list":
                flist = (p[2], p[3])
    tmap = {"float": "<f4", "float32": "<f4", "double": "<f8", "uchar": "u1", "uint8": "u1", "int": "<i4",
            "int32": "<i4", "uint": "<u4", "uint32": "<u4", "short": "<i2", "ushort": "<u2"}
    vdt = np.dtype([("p%d" % i, tmap[t]) for i, t in enumerate(vprops)])
    V = np.frombuffer(data, vdt, nv, end)
    V = np.stack([V["p0"], V["p1"], V["p2"]], 1).astype(np.float64)
    off = end + nv * vdt.itemsize
    F = np.zeros((0, 3), np.int64)
    if nf and flist:
        cdt, idt = np.dtype(tmap[flist[0]]), np.dtype(tmap[flist[1]])
        rec = np.dtype([("n", cdt), ("i", idt, 3)])
        raw = np.frombuffer(data, rec, nf, off)
        if (raw["n"] == 3).all():
            F = raw["i"].astype(np.int64)
    return V, F


def read_obj(path):
    """OBJ vertices (and faces) for registration; texture coordinates are not needed here."""
    V, F = [], []
    for ln in Path(path).read_text(errors="replace").splitlines():
        if ln.startswith("v "):
            V.append([float(x) for x in ln.split()[1:4]])
        elif ln.startswith("f "):
            idx = [int(t.split("/")[0]) for t in ln.split()[1:]]
            for k in range(1, len(idx) - 1):
                F.append([idx[0], idx[k], idx[k + 1]])
    V = np.asarray(V, float)
    F = np.asarray(F, np.int64)
    if len(F):
        F = np.where(F > 0, F - 1, F + len(V))
    return V, F


def surface_points(V, F):
    """Vertices plus triangle centroids (denser sampling of big triangles)."""
    if len(F) == 0:
        return V
    return np.concatenate([V, V[F].mean(1)])


# ---------------------------------------------------------------- nearest neighbours (no scipy)

class Grid:
    """Uniform hash grid for nearest-neighbour distance queries within `cell`."""
    def __init__(self, P, cell):
        self.P, self.cell = P, cell
        k = np.floor(P / cell).astype(np.int64)
        self.keys = {}
        for i, t in enumerate(map(tuple, k)):
            self.keys.setdefault(t, []).append(i)
        self.keys = {t: np.asarray(v) for t, v in self.keys.items()}

    def nearest(self, Q, maxd):
        """Distance to the nearest stored point (capped at maxd) and its index (-1 when none)."""
        d = np.full(len(Q), maxd)
        idx = np.full(len(Q), -1)
        r = int(math.ceil(maxd / self.cell))
        k = np.floor(Q / self.cell).astype(np.int64)
        for qi in range(len(Q)):
            best, bi = maxd, -1
            kx, ky, kz = k[qi]
            for dx in range(-r, r + 1):
                for dy in range(-r, r + 1):
                    for dz in range(-r, r + 1):
                        c = self.keys.get((kx + dx, ky + dy, kz + dz))
                        if c is None:
                            continue
                        dd = np.linalg.norm(self.P[c] - Q[qi], axis=1)
                        j = int(dd.argmin())
                        if dd[j] < best:
                            best, bi = dd[j], c[j]
            d[qi], idx[qi] = best, bi
        return d, idx


# ---------------------------------------------------------------- extraction

def horizontal_levels(P, N=None, bin_m=0.01, min_frac=0.02):
    """Heights of horizontal surfaces: peaks of the y histogram (of upward-facing points if normals
    are given), strongest first."""
    y = P[:, 1] if N is None else P[np.abs(N[:, 1]) > 0.9, 1]
    if len(y) < 10:
        return []
    lo, hi = y.min(), y.max()
    nb = max(1, int((hi - lo) / bin_m) + 1)
    h, edges = np.histogram(y, nb, (lo, lo + nb * bin_m))
    peaks = []
    for i in range(nb):
        if h[i] >= max(10, min_frac * len(y)) and h[i] == h[max(0, i - 2):i + 3].max():
            peaks.append(((edges[i] + edges[i + 1]) / 2, int(h[i])))
    return sorted(peaks, key=lambda t: -t[1])


def face_normals(V, F):
    n = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    return n / np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-12)


def find_support(V, F, seed, near=0.35):
    """Height of the highest upward-facing surface below the seed and around it (table top, else floor)."""
    if len(F):
        C = V[F].mean(1)
        N = face_normals(V, F)
        up = (np.abs(N[:, 1]) > 0.9)                    # horizontal, whichever way the mesh winds
        horiz = np.hypot(C[:, 0] - seed[0], C[:, 2] - seed[2])
        sel = up & (horiz < near) & (C[:, 1] < seed[1] + 0.02)
        ys = C[sel, 1]
    else:
        horiz = np.hypot(V[:, 0] - seed[0], V[:, 2] - seed[2])
        ys = V[(horiz < near) & (V[:, 1] < seed[1] + 0.02), 1]
    if len(ys) < 3:
        return float(V[:, 1].min())
    levels = horizontal_levels(np.stack([np.zeros_like(ys), ys, np.zeros_like(ys)], 1), min_frac=0.05)
    # the support is the top-most level with real area under the object; anything above the seed is not
    below = [y for y, n in levels if y <= seed[1] + 0.02]
    return float(max(below)) if below else float(np.percentile(ys, 5))


def room_planes(P, radius, seed, iters=300, rng=None):
    """Big vertical planes (walls, wardrobe sides) that run past the search radius: their points are
    not part of a free-standing object. Returns a boolean mask of points on such planes."""
    rng = rng or np.random.default_rng(0)
    mask = np.zeros(len(P), bool)
    rest = np.arange(len(P))
    for _ in range(4):
        if len(rest) < 50:
            break
        best, best_in = None, None
        for _ in range(iters):
            a, b = P[rng.choice(rest, 2, replace=False)]
            d = b - a
            d[1] = 0
            if np.linalg.norm(d) < 0.1:
                continue
            n = np.array([-d[2], 0, d[0]]) / np.linalg.norm(d)
            dist = np.abs((P[rest] - a) @ n)
            inl = rest[dist < PLANE_TOL]
            if best_in is None or len(inl) > len(best_in):
                best, best_in = (a, n), inl
        if best_in is None or len(best_in) < 0.08 * len(P):
            break
        Q = P[best_in]
        t = np.array([best[1][2], 0, -best[1][0]])
        along = (Q - seed) @ t
        tall = Q[:, 1].max() - Q[:, 1].min()
        # a room plane spans (nearly) the whole search diameter, or is wall-height
        if along.max() - along.min() > 1.6 * radius or tall > 1.8:
            mask[best_in] = True
            rest = np.setdiff1d(rest, best_in)
        else:
            break
    return mask


def flood(P, seed, voxel=VOXEL, max_extent=3.0):
    """Points connected to the seed through occupied voxels (26-neighbourhood)."""
    k = np.floor(P / voxel).astype(np.int64)
    occ = {}
    for i, t in enumerate(map(tuple, k)):
        occ.setdefault(t, []).append(i)
    d = np.linalg.norm(P - seed, axis=1)
    start = tuple(k[int(d.argmin())])
    seen, stack = {start}, [start]
    while stack:
        x, y, z = stack.pop()
        for dx in (-1, 0, 1):
            for dy in (-1, 0, 1):
                for dz in (-1, 0, 1):
                    n = (x + dx, y + dy, z + dz)
                    if n in occ and n not in seen:
                        c = (np.asarray(n) + 0.5) * voxel
                        if np.hypot(c[0] - seed[0], c[2] - seed[2]) <= max_extent:
                            seen.add(n)
                            stack.append(n)
    idx = [i for t in seen for i in occ[t]]
    return np.asarray(sorted(idx), np.int64), float(d.min())


def min_area_rect(XZ):
    """(yaw, centre xz, width along local x, depth along local z) of the smallest rectangle."""
    best = None
    for deg in np.arange(0, 90, 1.0):
        a = math.radians(deg)
        ex = np.array([math.cos(a), -math.sin(a)])        # local x in (x, z)
        ez = np.array([math.sin(a), math.cos(a)])
        u, v = XZ @ ex, XZ @ ez
        lo_u, hi_u = np.percentile(u, [0.5, 99.5])
        lo_v, hi_v = np.percentile(v, [0.5, 99.5])
        area = (hi_u - lo_u) * (hi_v - lo_v)
        if best is None or area < best[0]:
            c = ex * (lo_u + hi_u) / 2 + ez * (lo_v + hi_v) / 2
            best = (area, a, c, hi_u - lo_u, hi_v - lo_v)
    _, yaw, c, w, d = best
    return yaw, c, w, d


def extract(V, F, seed, radius=1.2):
    """The object at `seed` in a scene mesh -> (box dict, point indices into surface_points, stats)."""
    seed = np.asarray(seed, float)
    P = surface_points(V, F)
    horiz = np.hypot(P[:, 0] - seed[0], P[:, 2] - seed[2])
    near = (horiz < radius) & (np.abs(P[:, 1] - seed[1]) < 2.5)
    support = find_support(V, F, seed)
    keep = near & (P[:, 1] > support + SUPPORT_CLEAR)
    sub = np.nonzero(keep)[0]
    if len(sub) < 20:
        raise ValueError("nothing above the support around the seed (%d points)" % len(sub))
    walls = room_planes(P[sub], radius, seed)
    sub = sub[~walls]
    if len(sub) < 20:
        raise ValueError("only room surfaces around the seed")
    comp, dseed = flood(P[sub], seed, max_extent=radius)
    if dseed > 0.25:
        raise ValueError("the seed is %.2f m from the nearest scanned surface" % dseed)
    obj = sub[comp]
    Q = P[obj]
    yaw, c, w, d = min_area_rect(Q[:, [0, 2]])
    top = float(np.percentile(Q[:, 1], 99.5))
    h = max(0.02, top - support)
    box = {"center": [float(c[0]), support + h / 2, float(c[1])], "size": [float(w), float(h), float(d)],
           "yaw": float(yaw), "supportY": float(support), "points": int(len(obj))}
    stats = {"support_y": support, "points": int(len(obj)), "wall_points_dropped": int(walls.sum()),
             "seed_to_surface_m": dseed}
    return box, obj, stats


# ---------------------------------------------------------------- registration

def rot_y(a):
    c, s = math.cos(a), math.sin(a)
    return np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]])


def nearest_fn(P):
    """f(Q, maxd) -> (distance capped at maxd, index or -1) to the nearest of P (k-d tree; grid fallback)."""
    try:
        from scipy.spatial import cKDTree
    except ImportError:
        return Grid(P, 0.05).nearest
    tree = cKDTree(P)

    def f(Q, maxd):
        d, i = tree.query(Q, distance_upper_bound=maxd)
        ok = np.isfinite(d)
        return np.where(ok, d, maxd), np.where(ok, i, -1)
    return f


def register(M, target, support_y, samples=4000, rng=None):
    """Model points M (own frame, metric, +Y up) onto the scanned object's points `target` (world).
    Yaw + translation; the model's bottom rests on support_y. Returns (4x4 model->world, stats).

    Scored scan -> model: every scanned point should lie on the model, while model sides the scan never
    saw cost nothing (the phone keeps only a few seconds of mesh from one side).
    Model point m goes to world  rot_y(a) @ (m - mc) + (tx, support_y, tz)."""
    rng = rng or np.random.default_rng(0)
    Ms = M[rng.choice(len(M), min(samples, len(M)), replace=False)]
    Ts = target if len(target) <= samples else target[rng.choice(len(target), samples, replace=False)]
    mc = np.array([np.median(Ms[:, 0]), np.percentile(Ms[:, 1], 0.5), np.median(Ms[:, 2])])
    Z = Ms - mc
    near = nearest_fn(Z)
    lift = support_y
    model_r = float(np.percentile(np.hypot(Z[:, 0], Z[:, 2]), 95))

    def to_model(a, t, X):
        # world -> centred model frame: rot_y(a)^T (x - (tx, lift, tz)); row vectors: (x - o) @ rot_y(a)
        return (X - np.array([t[0], lift, t[1]])) @ rot_y(a)

    def score(a, t, X, maxd=0.15, keep=0.9):
        d, _ = near(to_model(a, t, X), maxd)
        d = np.sort(d)[: max(1, int(keep * len(d)))]
        return float(np.sqrt(np.mean(d ** 2)))

    # coarse: yaw sweep x a translation grid around the scan's centre (a one-sided scan's centre is
    # biased towards the side that was seen)
    sub = Ts[rng.choice(len(Ts), min(400, len(Ts)), replace=False)]
    tc = np.array([np.median(Ts[:, 0]), np.median(Ts[:, 2])])
    r = max(0.03, 0.6 * model_r)
    offs = np.linspace(-r, r, 7)
    best = None
    for deg in range(0, 360, 5):
        a = math.radians(deg)
        for ox in offs:
            for oz in offs:
                t = tc + (ox, oz)
                s_ = score(a, t, sub)
                if best is None or s_ < best[0]:
                    best = (s_, a, t)
    _, a, t = best
    # ICP, yaw + xz translation: 2-D Procrustes mapping matched model xz onto scanned xz.
    # rot_y(a) acts on (x, z) as [[c, s], [-s, c]] = standard rotation by -a.
    for _ in range(50):
        d, j = near(to_model(a, t, Ts), 0.10)
        has = j >= 0
        if has.sum() < 20:
            break
        ok = has & (d <= max(0.015, np.percentile(d[has], 85)))
        A, B = Z[j[ok]][:, [0, 2]], Ts[ok][:, [0, 2]]
        Am, Bm = A.mean(0), B.mean(0)
        A0, B0 = A - Am, B - Bm
        th = math.atan2(np.sum(A0[:, 0] * B0[:, 1] - A0[:, 1] * B0[:, 0]), np.sum(A0[:, 0] * B0[:, 0] + A0[:, 1] * B0[:, 1]))
        c, s_ = math.cos(th), math.sin(th)
        t_new = Bm - np.array([[c, -s_], [s_, c]]) @ Am
        a_new = -th
        done = abs(math.remainder(a_new - a, 2 * math.pi)) < 1e-5 and np.linalg.norm(t_new - t) < 1e-5
        a, t = a_new, t_new
        if done:
            break
    d, _ = near(to_model(a, t, Ts), 0.15)
    T = np.eye(4)
    T[:3, :3] = rot_y(a)
    T[:3, 3] = np.array([t[0], lift, t[1]]) - rot_y(a) @ mc
    stats = {"yaw_deg": math.degrees(a) % 360, "rmse_trimmed_m": score(a, t, Ts),
             "inliers_3cm": float((d < 0.03).mean()), "coarse_rmse_m": best[0], "scan_points": int(len(Ts))}
    return T, stats


def box_from_points(P, support_y):
    yaw, c, w, d = min_area_rect(P[:, [0, 2]])
    top = float(np.percentile(P[:, 1], 99.8))
    h = max(0.02, top - support_y)
    return {"center": [float(c[0]), support_y + h / 2, float(c[1])], "size": [float(w), float(h), float(d)],
            "yaw": float(yaw), "supportY": float(support_y), "points": int(len(P))}


def write_obj_transformed(src, dst, M):
    """Copy an OBJ applying the 4x4 M to v and (rotation part) vn lines; mtllib/vt/f kept."""
    R = M[:3, :3]
    out = []
    for ln in Path(src).read_text(errors="replace").splitlines():
        if ln.startswith("v "):
            p = ln.split()
            v = M @ np.array([float(p[1]), float(p[2]), float(p[3]), 1.0])
            out.append("v %.6f %.6f %.6f" % tuple(v[:3]) + ("" if len(p) <= 4 else " " + " ".join(p[4:])))
        elif ln.startswith("vn "):
            p = ln.split()
            n = R @ np.array([float(p[1]), float(p[2]), float(p[3])])
            n /= max(np.linalg.norm(n), 1e-12)
            out.append("vn %.6f %.6f %.6f" % tuple(n))
        else:
            out.append(ln)
    Path(dst).write_text("\n".join(out) + "\n")


USDZ_TO_OBJ = r"""
import bpy, sys
src, dst = sys.argv[sys.argv.index("--") + 1:][:2]
import os
bpy.ops.wm.read_factory_settings(use_empty=True)
out = os.path.dirname(os.path.abspath(dst))
# textures as real files beside the OBJ (the default packs them into the scene, and the OBJ exporter
# then has nothing to copy or reference)
bpy.ops.wm.usd_import(filepath=src, import_textures_mode="IMPORT_COPY", import_textures_dir=out + os.sep)
for img in bpy.data.images:
    if img.packed_file is not None and img.source == "FILE":
        img.filepath_raw = os.path.join(out, bpy.path.clean_name(img.name) + ".png")
        img.file_format = "PNG"
        img.save()
bpy.ops.wm.obj_export(filepath=dst, export_materials=True, path_mode="RELATIVE", forward_axis="NEGATIVE_Z", up_axis="Y",
                      export_selected_objects=False, apply_modifiers=True)
"""


def usdz_to_obj(usdz, obj, blender=None):
    """Object Capture's USDZ -> OBJ (+ .mtl and textures beside it, +Y up, metres) through Blender's USD
    importer. Returns the OBJ path, or raises RuntimeError."""
    import os, shutil, subprocess, tempfile
    blender = blender or os.environ.get("BLENDER") or shutil.which("blender")
    if not blender:
        raise RuntimeError("Blender not found (set BLENDER=...) to read the Object Capture model")
    Path(obj).parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False) as f:
        f.write(USDZ_TO_OBJ)
        script = f.name
    try:
        r = subprocess.run([blender, "-b", "--factory-startup", "--python-exit-code", "1", "--python", script, "--",
                            str(usdz), str(obj)], capture_output=True, text=True, timeout=600)
    finally:
        os.unlink(script)
    if r.returncode != 0 or not Path(obj).exists():
        raise RuntimeError("USDZ conversion failed: " + (r.stderr or r.stdout)[-400:])
    return Path(obj)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sp = ap.add_subparsers(dest="cmd", required=True)
    e = sp.add_parser("extract")
    e.add_argument("mesh")
    e.add_argument("--seed", nargs=3, type=float, required=True)
    e.add_argument("--radius", type=float, default=1.2)
    r = sp.add_parser("register")
    r.add_argument("model")
    r.add_argument("mesh")
    r.add_argument("--seed", nargs=3, type=float, required=True)
    r.add_argument("--radius", type=float, default=1.2)
    a = ap.parse_args(argv)
    V, F = read_ply(a.mesh)
    box, idx, st = extract(V, F, a.seed, a.radius)
    if a.cmd == "extract":
        print(json.dumps({"box": box, "stats": st}, indent=1))
        return 0
    MV, MF = read_obj(a.model)
    T, rs = register(surface_points(MV, MF), surface_points(V, F)[idx], box["supportY"])
    print(json.dumps({"model_to_world": T.tolist(), "stats": rs, "extracted_box": box}, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
