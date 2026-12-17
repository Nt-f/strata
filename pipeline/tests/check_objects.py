#!/usr/bin/env python3
"""Synthetic test of objects.py: a LiDAR-like room mesh (5 cm triangles, 4 mm noise) with a floor, a
wall, a table, an L-shaped object on the table and a box "chair" against the wall.

  - extract() at a seed on the L object: support = table top, box matches the L's footprint/height
  - extract() at the chair: the wall is dropped, box matches the chair
  - register(): a fine model of the L (own frame: turned 137 deg, shifted, raised) lands back on
    the true placement within 2 cm / 3 deg
"""
import math, sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import objects as ob  # noqa: E402

rng = np.random.default_rng(7)


def grid_quad(o, a, b, res):
    """Triangulated parallelogram o + s*a + t*b, s,t in [0,1], ~res metres per triangle edge."""
    na = max(1, int(round(np.linalg.norm(a) / res)))
    nb = max(1, int(round(np.linalg.norm(b) / res)))
    s, t = np.meshgrid(np.linspace(0, 1, na + 1), np.linspace(0, 1, nb + 1), indexing="ij")
    V = o + s[..., None] * a + t[..., None] * b
    V = V.reshape(-1, 3)
    F = []
    for i in range(na):
        for j in range(nb):
            k = i * (nb + 1) + j
            F += [[k, k + nb + 1, k + 1], [k + 1, k + nb + 1, k + nb + 2]]
    return V, np.asarray(F)


def box_mesh(c, size, yaw, res, bottom=True):
    """Closed upright box: centre c, size (w, h, d), turned by yaw (FORMAT.md convention)."""
    w, h, d = size
    ex, ey, ez = ob.rot_y(yaw) @ np.array([1.0, 0, 0]), np.array([0, 1.0, 0]), ob.rot_y(yaw) @ np.array([0, 0, 1.0])
    # FORMAT: local x = (cos, 0, -sin) = rot_y(yaw) @ x  (rot_y(a) x = (c, 0, -s)) ✓
    o = np.asarray(c, float) - ex * w / 2 - ey * h / 2 - ez * d / 2
    faces = [(o, ex * w, ez * d), (o + ey * h, ex * w, ez * d), (o, ex * w, ey * h), (o + ez * d, ex * w, ey * h),
             (o, ez * d, ey * h), (o + ex * w, ez * d, ey * h)]
    if not bottom:
        faces = faces[1:]
    Vs, Fs, n = [], [], 0
    for q in faces:
        V, F = grid_quad(*q, res)
        Vs.append(V)
        Fs.append(F + n)
        n += len(V)
    return np.concatenate(Vs), np.concatenate(Fs)


def merge(parts):
    Vs, Fs, n = [], [], 0
    for V, F in parts:
        Vs.append(V)
        Fs.append(F + n)
        n += len(V)
    return np.concatenate(Vs), np.concatenate(Fs)


def L_shape(c_base, yaw, res):
    """An L: 0.40 x 0.12 x 0.10 bar plus a 0.10 x 0.30 x 0.10 upright at one end. Base centre of the
    bar at c_base. Returns mesh in world."""
    R = ob.rot_y(yaw)
    bar_c = np.asarray(c_base) + np.array([0, 0.06, 0])
    up_c = np.asarray(c_base) + R @ np.array([0.15, 0.12 + 0.15, 0])
    return merge([box_mesh(bar_c, (0.40, 0.12, 0.10), yaw, res, bottom=False),
                  box_mesh(up_c, (0.10, 0.30, 0.10), yaw, res, bottom=False)])


def lidarize(V, F, noise=0.004):
    return V + rng.normal(0, noise, V.shape), F


def scene():
    res = 0.05
    floor = grid_quad(np.array([-2.0, 0, -2]), np.array([4.0, 0, 0]), np.array([0, 0, 4.0]), res)
    wall = grid_quad(np.array([-2.0, 0, -2]), np.array([4.0, 0, 0]), np.array([0, 2.5, 0]), res)
    table_top = box_mesh((0.4, 0.735, 0.3), (1.2, 0.03, 0.7), 0.2, res)
    legs = [box_mesh(p, (0.05, 0.72, 0.05), 0.2, res) for p in
            [(-0.12, 0.36, 0.1), (0.92, 0.36, 0.33), (-0.08, 0.36, 0.55), (0.95, 0.36, 0.0)]]
    L_true = {"base": np.array([0.35, 0.75, 0.32]), "yaw": math.radians(25)}
    Lw = L_shape(L_true["base"], L_true["yaw"], res)
    chair = box_mesh((-1.2, 0.45, -1.72), (0.5, 0.9, 0.5), 0.0, res)     # 2 cm off the wall
    V, F = merge([floor, wall, table_top, *legs, Lw, chair])
    return lidarize(V, F), L_true


def main():
    (V, F), L_true = scene()
    fails = []

    def check(name, cond, detail):
        print(("  ok   " if cond else "  FAIL ") + name + " (" + detail + ")")
        if not cond:
            fails.append(name)

    # 1. the L on the table
    seed = L_true["base"] + np.array([0, 0.10, 0])
    box, idx, st = ob.extract(V, F, seed)
    check("L support is the table top", abs(st["support_y"] - 0.75) < 0.02, "%.3f" % st["support_y"])
    check("L height", abs(box["size"][1] - 0.42) < 0.03, "%.3f" % box["size"][1])
    fp = sorted(box["size"][::2])
    check("L footprint", abs(fp[0] - 0.10) < 0.04 and abs(fp[1] - 0.40) < 0.04, "%.3f x %.3f" % tuple(fp))
    cxz = np.array([box["center"][0], box["center"][2]])
    check("L centre", np.linalg.norm(cxz - L_true["base"][[0, 2]]) < 0.05, str(np.round(cxz, 3)))

    # 2. the chair against the wall
    cb, cidx, cst = ob.extract(V, F, (-1.2, 0.7, -1.6))
    check("chair support is the floor", abs(cst["support_y"]) < 0.02, "%.3f" % cst["support_y"])
    check("chair: wall dropped", cst["wall_points_dropped"] > 100, str(cst["wall_points_dropped"]))
    check("chair size", np.allclose(sorted(cb["size"][::2]), [0.5, 0.5], atol=0.05) and abs(cb["size"][1] - 0.9) < 0.04,
          str(np.round(cb["size"], 3)))

    # 3. register a fine model of the L given in its own frame
    MV, MF = L_shape(np.zeros(3), 0.0, 0.01)
    yaw0, shift0 = math.radians(137), np.array([3.0, 1.2, -5.0])
    MV = MV @ ob.rot_y(yaw0).T + shift0                      # "Object Capture frame": turned, moved, raised
    P = ob.surface_points(V, F)
    truth, _ = L_shape(L_true["base"], L_true["yaw"], 0.01)
    # all round, and as the phone saves it: only the side facing one viewpoint (+ the top)
    c = P[idx].mean(0)
    for label, view in (("all round", None), ("one side", np.array([0.8, 0.0, 0.6])),
                        ("other side", np.array([-0.3, 0.0, -0.95]))):
        tgt = P[idx]
        if view is not None:
            v = view / np.linalg.norm(view)
            tgt = tgt[(tgt - c) @ v > -0.01]
        T, rs = ob.register(ob.surface_points(MV, MF), tgt, box["supportY"])
        placed = MV @ T[:3, :3].T + T[:3, 3]
        err = np.linalg.norm(placed - truth, axis=1)
        dyaw = math.degrees(math.remainder(math.radians(rs["yaw_deg"]) - (L_true["yaw"] - yaw0), 2 * math.pi))
        check("registration (%s, %d scan points)" % (label, len(tgt)),
              np.median(err) < 0.02 and abs(dyaw) < 3 and rs["inliers_3cm"] > 0.6,
              "median %.3f m, yaw %.1f deg off, %.0f%% of the scan within 3 cm"
              % (np.median(err), dyaw, 100 * rs["inliers_3cm"]))

    print("\nPASS" if not fails else "\nFAIL: " + ", ".join(fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
