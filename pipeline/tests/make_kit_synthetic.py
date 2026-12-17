#!/usr/bin/env python3
"""Write a synthetic Strata project (docs/FORMAT.md "Projects") for testing kit.py / blender_build.py.

    make_kit_synthetic.py OUT_DIR

OUT_DIR/Bedroom_20261217_150412/   the project (project.json + assets/)
OUT_DIR/ingest_out/<material>/material/   a fake material-fitter output

The room is 4 x 3.5 x 2.6 m, rotated 20 deg about +Y and offset from the origin; the floor is at y = -1.3
(ARKit's origin is where the phone started). Two walls face into the room, two face out, so the
builder must decide "outward" itself. The scanned table has yaw 30 deg, w != d, and an asymmetric
marker block on its top at box-local (+0.4, 0.75, +0.2).
"""
import json, math, struct, sys
from pathlib import Path
import numpy as np
import cv2

PROJECT = "Bedroom_20261217_150412"
ROOM_YAW = math.radians(20.0)
ROOM_OFF = np.array([0.7, 0.0, -0.4])
FLOOR_Y = -1.3
RW, RD, RH = 4.0, 3.5, 2.6
OBJ_YAW = math.radians(30.0)
OBJ_SIZE = [1.2, 0.75, 0.6]
IMG_W, IMG_H = 160, 120
K_LAND = [150.0, 150.0, 86.5, 55.0]
K_PORT = [140.0, 140.0, 57.0, 84.5]


def roty(a):
    c, s = math.cos(a), math.sin(a)
    return np.array([[c, 0, s], [0, 1, 0], [-s, 0, c]])     # right-handed about +Y: x → (c, 0, −s)


def room_pt(x, y, z):
    """Room-local (x across, y above floor, z along) → ARKit world."""
    return roty(ROOM_YAW) @ np.array([x, y, z]) + ROOM_OFF + np.array([0, FLOOR_Y, 0])


def room_dir(x, y, z):
    return roty(ROOM_YAW) @ np.array([x, y, z], float)


def T_from(xax, yax, zax, origin):
    T = np.eye(4)
    T[:3, 0], T[:3, 1], T[:3, 2], T[:3, 3] = xax, yax, zax, origin
    return T


def planar_T(normal, center):
    z = np.asarray(normal, float) / np.linalg.norm(normal)
    y = np.array([0.0, 1, 0])
    x = np.cross(y, z)
    return T_from(x, y, z, center)


def look_at(eye, target, roll_deg=0.0):
    """ARKit camera c2w (+x right, +y up, looks down −z)."""
    f = np.asarray(target, float) - eye
    f /= np.linalg.norm(f)
    x = np.cross(f, [0, 1, 0])
    x /= np.linalg.norm(x)
    y = np.cross(-f, x)
    r = math.radians(roll_deg)
    x, y = math.cos(r) * x + math.sin(r) * y, -math.sin(r) * x + math.cos(r) * y
    return T_from(x, y, -f, eye)


def jdump(obj, p):
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(obj, indent=1))


def capture_json(asset, kind, name, mode="ar", reloc=True, anchor="room_20261217_150530"):
    return {"format": "strata-capture", "version": 1, "app": "1.0 (1)", "device": "iPhone16,1", "os": "iOS 26.1",
            "mode": mode, "name": name, "started": "2026-12-17T15:05:30Z", "duration_s": 10.0,
            "project": {"id": PROJECT, "asset": asset, "kind": kind, "name": name, "anchor": anchor,
                        "relocalized": reloc,
                        "session_to_project": np.eye(4).reshape(-1).tolist() if reloc else None}}


def write_stills(adir, cams):
    """cams: list of (c2w 4x4, K, w, h)."""
    lines = []
    for i, (c2w, K, w, h) in enumerate(cams):
        f = "%06d.jpg" % i
        img = np.zeros((h, w, 3), np.uint8)
        img[..., 0] = np.linspace(40, 220, w)[None, :]
        img[..., 1] = np.linspace(40, 220, h)[:, None]
        img[..., 2] = 30 * (i + 1)
        (adir / "stills").mkdir(parents=True, exist_ok=True)
        cv2.imwrite(str(adir / "stills" / f), img)
        lines.append(json.dumps({"i": i, "file": f, "t": 100.0 + i, "pose": c2w.reshape(-1).tolist(), "K": K,
                                 "w": w, "h": h, "track": "normal", "exp": 0.01, "iso": 320, "d": False,
                                 "source": "arkit-hires"}))
    (adir / "stills" / "stills.jsonl").write_text("\n".join(lines) + "\n")


def write_mesh_ply(path, V, F):
    """Same layout as App MeshExporter: float xyz, uchar count + int32 indices, binary LE."""
    hdr = ("ply\nformat binary_little_endian 1.0\ncomment Strata ARKit scene mesh, ARKit world (metres, +Y up)\n"
           "element vertex %d\nproperty float x\nproperty float y\nproperty float z\nelement face %d\n"
           "property list uchar int vertex_indices\nend_header\n" % (len(V), len(F)))
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        f.write(hdr.encode())
        f.write(np.asarray(V, "<f4").tobytes())
        for t in F:
            f.write(struct.pack("<Biii", 3, *t))


def add_box(V, F, lo, hi, xf):
    base = len(V)
    for x in (lo[0], hi[0]):
        for y in (lo[1], hi[1]):
            for z in (lo[2], hi[2]):
                V.append(xf(np.array([x, y, z])))
    for a, b, c, d in ((0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)):
        F.append((base + a, base + b, base + c))
        F.append((base + a, base + c, base + d))


def obj_axes():
    c, s = math.cos(OBJ_YAW), math.sin(OBJ_YAW)
    return np.array([c, 0, -s]), np.array([0, 1.0, 0]), np.array([s, 0, c])


def obj_center():
    return room_pt(0.9, OBJ_SIZE[1] / 2, -0.6)


def make(out):
    out = Path(out)
    root = out / PROJECT
    A = root / "assets"
    room_id, obj_id, obj2_id = "room_20261217_150530", "desk_20261217_151002", "chair_20261217_151500"
    fx1, fx2, ph_id, mat_id = "smoke_20261217_152000", "vent_20261217_152100", "photos_20261217_152200", "oakfloor_20261217_152300"
    # the anchor room is written with relocalized=false: kit.py must treat the anchor as in-frame anyway
    assets = [(room_id, "room", "Room scan", False), (obj_id, "object", "Desk", True), (obj2_id, "object", "Chair", False),
              (fx1, "fixture", "Smoke detector", True), (fx2, "fixture", "Vent", True),
              (ph_id, "photos", "Placement photos", True), (mat_id, "material", "Oak floor", True)]
    jdump({"format": "strata-project", "version": 1, "id": PROJECT, "name": "Bedroom", "created": "2026-12-17T15:04:12Z",
           "anchor": room_id, "assets": [{"id": i, "kind": k, "name": n, "created": "2026-12-17T15:05:30Z", "relocalized": r}
                                        for i, k, n, r in assets]}, root / "project.json")
    for i, k, n, r in assets:
        jdump(capture_json(i, k, n, reloc=r), A / i / "capture.json")

    # ---- room: elements
    els = []
    walls = {
        "A": (room_pt(0, RH / 2, -RD / 2), room_dir(0, 0, 1), RW),     # faces in
        "B": (room_pt(0, RH / 2, RD / 2), room_dir(0, 0, 1), RW),      # faces out
        "C": (room_pt(-RW / 2, RH / 2, 0), room_dir(1, 0, 0), RD),     # faces in
        "D": (room_pt(RW / 2, RH / 2, 0), room_dir(1, 0, 0), RD),      # faces out
    }
    wall_ids = {}
    for k, (c, n, w) in walls.items():
        wid = "WALL-%s" % k
        wall_ids[k] = wid
        els.append({"id": wid, "kind": "wall", "category": "wall", "attributes": {}, "parent": None,
                    "transform": planar_T(n, c).reshape(-1).tolist(), "dimensions": [w, RH, 0], "polygon": [],
                    "confidence": "high"})
    els.append({"id": "DOOR-1", "kind": "door", "category": "door", "attributes": {"isOpen": False}, "parent": wall_ids["A"],
                "transform": planar_T(room_dir(0, 0, 1), room_pt(0.8, 1.0, -RD / 2)).reshape(-1).tolist(),
                "dimensions": [0.9, 2.0, 0], "polygon": [], "confidence": "high"})
    els.append({"id": "WIN-1", "kind": "window", "category": "window", "attributes": {}, "parent": wall_ids["C"],
                "transform": planar_T(room_dir(1, 0, 0), room_pt(-RW / 2, 1.4, 0.3)).reshape(-1).tolist(),
                "dimensions": [1.2, 1.0, 0], "polygon": [], "confidence": "medium"})
    # floor: local z = up, local x = room x, local y = room −z (right-handed), polygon in element frame
    fT = T_from(room_dir(1, 0, 0), room_dir(0, 0, -1), np.array([0, 1.0, 0]), room_pt(0, 0, 0))
    els.append({"id": "FLOOR-1", "kind": "floor", "category": "floor", "attributes": {}, "parent": None,
                "transform": fT.reshape(-1).tolist(), "dimensions": [RW, RD, 0],
                "polygon": [[-RW / 2, -RD / 2, 0], [RW / 2, -RD / 2, 0], [RW / 2, RD / 2, 0], [-RW / 2, RD / 2, 0]],
                "confidence": "high"})
    # RoomPlan objects: the table (matches the scanned desk; dims given with w < d) and an unscanned sofa
    ex, ey, ez = obj_axes()
    tT = T_from(ez, ey, -ex, obj_center())          # x/z swapped vs the desk box
    els.append({"id": "OBJ-TABLE", "kind": "object", "category": "table", "attributes": {}, "parent": None,
                "transform": tT.reshape(-1).tolist(), "dimensions": [0.62, 0.74, 1.18], "polygon": [], "confidence": "high"})
    sy = ROOM_YAW + math.radians(10)
    R = roty(sy)
    sT = T_from(R[:, 0], R[:, 1], R[:, 2], room_pt(-1.0, 0.4, 1.0))
    els.append({"id": "OBJ-SOFA", "kind": "object", "category": "sofa", "attributes": {}, "parent": None,
                "transform": sT.reshape(-1).tolist(), "dimensions": [0.9, 0.8, 2.0], "polygon": [], "confidence": "medium"})
    jdump({"version": 1, "story": 0, "elements": els}, A / room_id / "room" / "elements.json")
    (A / room_id / "worldmap.arworldmap").write_bytes(b"fake-worldmap")
    eye = room_pt(1.5, 1.6, 1.4)
    write_stills(A / room_id, [(look_at(eye, room_pt(-1, 1, -1), 5), K_LAND, IMG_W, IMG_H),
                               (look_at(room_pt(-1.5, 1.5, 1.2), room_pt(1, 0.8, -1), -8), K_LAND, IMG_W, IMG_H)])

    # ---- object: table mesh + floor patch + clutter, ARKit world
    c = obj_center()
    base = c - ey * OBJ_SIZE[1] / 2
    xf = lambda p: base + ex * p[0] + ey * p[1] + ez * p[2]
    V, F = [], []
    w, h, d = OBJ_SIZE
    add_box(V, F, (-w / 2, h - 0.03, -d / 2), (w / 2, h, d / 2), xf)            # top
    for sx in (-1, 1):
        for sz in (-1, 1):
            add_box(V, F, (sx * (w / 2 - 0.05) - 0.025, 0, sz * (d / 2 - 0.05) - 0.025),
                    (sx * (w / 2 - 0.05) + 0.025, h - 0.03, sz * (d / 2 - 0.05) + 0.025), xf)
    add_box(V, F, (0.37, h, 0.17), (0.43, h + 0.02, 0.23), xf)                 # marker on top, local (+0.4, ., +0.2)
    n0 = len(V)
    g = np.linspace(-1.5, 1.5, 11)
    for a in g:
        for b in g:
            V.append(xf(np.array([a, 0.002 * math.sin(7 * a + 3 * b), b])))     # floor patch, ~flat
    for i in range(10):
        for j in range(10):
            p = n0 + i * 11 + j
            F.append((p, p + 1, p + 12))
            F.append((p, p + 12, p + 11))
    add_box(V, F, (1.2, 0, 1.0), (1.5, 0.5, 1.3), xf)                          # clutter outside the crop
    write_mesh_ply(A / obj_id / "mesh" / "mesh.ply", np.array(V), F)
    jdump({"category": "table", "seed": (c + ey * h / 2).tolist(),
           "box": {"center": c.tolist(), "size": OBJ_SIZE, "yaw": OBJ_YAW, "supportY": float(base[1]), "points": 4200},
           "fit_source": "scene-mesh", "fitted_at": "2026-12-17T15:10:30Z"}, A / obj_id / "object.json")
    write_stills(A / obj_id, [(look_at(c + np.array([1.2, 0.8, 1.0]), c, 3), K_LAND, IMG_W, IMG_H),
                              (look_at(c + np.array([-1.0, 0.9, 1.1]), c, -4), K_LAND, IMG_W, IMG_H)])
    # unrelocalized object: own session frame, flagged, not placed
    jdump({"category": "chair", "seed": [0, 0, 0], "box": {"center": [0.2, -1.0, 0.1], "size": [0.5, 0.9, 0.5], "yaw": 0.1,
                                                          "supportY": -1.45, "points": 900},
           "fit_source": "scene-mesh", "fitted_at": "2026-12-17T15:15:30Z"}, A / obj2_id / "object.json")

    # ---- fixtures
    sp = room_pt(0.5, RH, 0.2)
    jdump({"category": "smoke detector", "position": sp.tolist(), "normal": [0, -1, 0], "measure": None, "stills": [0]},
          A / fx1 / "fixture.json")
    write_stills(A / fx1, [(look_at(sp + np.array([0.3, -1.0, 0.2]), sp, 0), K_LAND, IMG_W, IMG_H)])
    vp = room_pt(RW / 2, 0.3, -0.8)
    vn = room_dir(-1, 0, 0)
    jdump({"category": "vent", "position": vp.tolist(), "normal": vn.tolist(),
           "measure": {"a": vp.tolist(), "b": (vp + room_dir(0, 0, 0.3)).tolist(), "length": 0.3}, "stills": [0]},
          A / fx2 / "fixture.json")
    write_stills(A / fx2, [(look_at(vp + vn * 1.0 + np.array([0, 0.5, 0]), vp, 2), K_LAND, IMG_W, IMG_H)])

    # ---- placement photos (one portrait image to exercise sensor fit)
    write_stills(A / ph_id, [(look_at(room_pt(1.6, 1.5, 1.5), c, 12), K_LAND, IMG_W, IMG_H),
                             (look_at(room_pt(-1.7, 1.2, 1.4), c + np.array([0.2, 0.1, 0]), -15), K_LAND, IMG_W, IMG_H),
                             (look_at(room_pt(0.2, 1.8, 1.6), room_pt(-1.0, 0.4, 1.0) + np.array([0, 0, -0.3]), 7),
                              K_PORT, IMG_H, IMG_W)])

    # ---- material sample + fake fitter output
    jdump({"label": "oak floor", "applies_to": "floor",
           "plane": {"origin": room_pt(1, 0, 1).tolist(), "normal": [0, 1, 0], "u": room_dir(1, 0, 0).tolist(), "size": [0.3, 0.3]},
           "repeat_m": None, "torch": {"level": 1.0, "period_frames": 12, "ok": True},
           "exposure_locked": True, "white_balance_locked": True}, A / mat_id / "material.json")
    mo = out / "ingest_out" / mat_id / "material"
    mo.mkdir(parents=True, exist_ok=True)
    yy, xx = np.mgrid[0:64, 0:64]
    chk = (((xx // 8) + (yy // 8)) % 2).astype(np.uint8)
    cv2.imwrite(str(mo / "albedo.png"), np.dstack([60 + 80 * chk, 100 + 60 * chk, 140 + 40 * chk]).astype(np.uint8))
    cv2.imwrite(str(mo / "normal.png"), np.dstack([np.full((64, 64), 255), np.full((64, 64), 128), np.full((64, 64), 128)]).astype(np.uint8))
    cv2.imwrite(str(mo / "roughness.png"), (100 + 50 * chk).astype(np.uint8))
    cv2.imwrite(str(mo / "height.png"), (128 + 40 * chk).astype(np.uint8))
    jdump({"size_m": [0.3, 0.3], "label": "oak floor"}, mo / "material_out.json")
    return root


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit(__doc__)
    print(make(sys.argv[1]))
