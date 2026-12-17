#!/usr/bin/env python3
"""End-to-end test of the room kit: synthetic project → kit.py → blender_build.py (headless) → checks.

    check_kit.py [--work DIR] [--blender /usr/bin/blender]

Expectations are computed here from docs/FORMAT.md (element transforms, upright-box formula, ARKit
camera model), not by importing kit.py. Inside Blender this same file runs as a probe
(`--probe SPEC OUT`) that dumps vertices, ray casts and camera projections to JSON.
"""
import json, math, os, subprocess, sys, tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
PIPE = HERE.parent


# ================================================================ Blender-side probe

def probe(spec_path, out_path):
    import bpy
    from mathutils import Vector
    from bpy_extras.object_utils import world_to_camera_view
    spec = json.loads(Path(spec_path).read_text())
    sc = bpy.context.scene
    res = {"objects": {}, "rays": [], "proj": {}, "materials": {}}
    for ob in bpy.data.objects:
        d = {"type": ob.type, "collections": [c.name for c in ob.users_collection],
             "matrix": [list(r) for r in ob.matrix_world],
             "props": {k: (v if isinstance(v, (int, float, str)) else list(v)) for k, v in ob.items()
                       if isinstance(v, (int, float, str)) or hasattr(v, "__len__")}}
        if ob.type == "MESH":
            d["verts"] = [list(ob.matrix_world @ v.co) for v in ob.data.vertices]
            d["materials"] = [m.name for m in ob.data.materials if m]
            me = ob.data
            uvl = me.uv_layers.get("strata_uv")
            pl = me.attributes.get("strata_part")
            if uvl is not None:
                parts = {}
                for poly in me.polygons:
                    k = pl.data[poly.index].value if pl is not None else 0
                    q = parts.setdefault(k, {"u": [], "v": [], "mat": set(), "area": -1.0})
                    if poly.area > q["area"] + 1e-9:       # broad face of the part = its largest polygon
                        q["area"] = poly.area
                        q["u"] = [uvl.data[li].uv[0] for li in poly.loop_indices]
                        q["v"] = [uvl.data[li].uv[1] for li in poly.loop_indices]
                    m = me.materials[poly.material_index] if me.materials else None
                    q["mat"].add(m.name if m else "")
                d["uv_parts"] = {str(k): {"u_range": max(q["u"]) - min(q["u"]), "v_range": max(q["v"]) - min(q["v"]),
                                          "materials": sorted(q["mat"])} for k, q in parts.items()}
        res["objects"][ob.name] = d
    for r in spec.get("rays", []):
        ob = bpy.data.objects[r["object"]]
        inv = ob.matrix_world.inverted()
        o = inv @ Vector(r["origin"])
        dvec = (inv.to_3x3() @ Vector(r["dir"])).normalized()
        hit, loc, nrm, idx = ob.ray_cast(o, dvec)
        res["rays"].append({"hit": bool(hit), "loc": list(ob.matrix_world @ loc) if hit else None})
    for ob in bpy.data.objects:
        if ob.type != "CAMERA":
            continue
        sc.render.resolution_x, sc.render.resolution_y = int(ob["w"]), int(ob["h"])
        sc.render.pixel_aspect_x = sc.render.pixel_aspect_y = 1.0
        out = []
        for p in spec.get("points", []):
            v = world_to_camera_view(sc, ob, Vector(p))
            out.append([v.x * ob["w"], (1.0 - v.y) * ob["h"], v.z])
        res["proj"][ob.name] = out
    for m in bpy.data.materials:
        if not m.use_nodes:
            continue
        nodes = m.node_tree.nodes
        imgs = [n.image.name for n in nodes if n.type == "TEX_IMAGE" and n.image]
        mp = next((n for n in nodes if n.type == "MAPPING"), None)
        scale = None
        if mp is not None:
            s = next(s for s in mp.inputs if s.identifier == "Scale")
            scale = list(s.default_value)
        res["materials"][m.name] = {"images": imgs, "scale": scale, "fitted": bool(m.get("fitted", False))}
    Path(out_path).write_text(json.dumps(res))


if "--probe" in sys.argv:
    a = sys.argv[sys.argv.index("--probe") + 1:]
    probe(a[0], a[1])
    sys.exit(0)


# ================================================================ host-side test

import numpy as np  # noqa: E402

PY = sys.executable
FAILS = []


def check(cond, msg):
    print(("  ok   " if cond else "  FAIL ") + msg)
    if not cond:
        FAILS.append(msg)


def run(cmd):
    r = subprocess.run([str(c) for c in cmd], capture_output=True, text=True)
    if r.returncode != 0:
        print(r.stdout[-4000:], r.stderr[-4000:])
        raise SystemExit("command failed: %s" % " ".join(map(str, cmd)))
    return r.stdout


def bv(p):
    p = np.asarray(p, float)
    return np.array([p[0], -p[2], p[1]])


def mat(rowmajor):
    return np.asarray(rowmajor, float).reshape(4, 4)


def box_corners_arkit(box):
    """FORMAT.md: local x = (cos, 0, −sin), local z = (sin, 0, cos), centre = box centre."""
    y = box["yaw"]
    ex, ey, ez = np.array([math.cos(y), 0, -math.sin(y)]), np.array([0, 1.0, 0]), np.array([math.sin(y), 0, math.cos(y)])
    w, h, d = box["size"]
    c = np.asarray(box["center"], float)
    return [c + sx * ex * w / 2 + sy * ey * h / 2 + sz * ez * d / 2 for sx in (-1, 1) for sy in (-1, 1) for sz in (-1, 1)]


def nearest(pts, q):
    pts = np.asarray(pts, float)
    return float(np.min(np.linalg.norm(pts - np.asarray(q, float), axis=1))) if len(pts) else 1e9


def read_stl(p):
    b = Path(p).read_bytes()
    n = int.from_bytes(b[80:84], "little")
    rec = np.frombuffer(b, np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]), n, 84)
    return rec["v"].reshape(-1, 3).astype(float), rec["n"]


def write_stl(p, tris):
    tris = np.asarray(tris, np.float32)
    rec = np.zeros(len(tris), np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]))
    rec["v"] = tris
    with open(p, "wb") as f:
        f.write(b"test model".ljust(80, b" "))
        f.write(len(tris).to_bytes(4, "little"))
        f.write(rec.tobytes())


def box_tris(lo, hi):
    V = np.array([[x, y, z] for x in (lo[0], hi[0]) for y in (lo[1], hi[1]) for z in (lo[2], hi[2])], float)
    out = []
    for a, b, c, d in ((0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)):
        out += [[V[a], V[b], V[c]], [V[a], V[c], V[d]]]
    return out


def pinhole(c2w_rowmajor, K, Xw):
    """ARKit camera → OpenCV: c2w_cv = c2w · diag(1, −1, −1, 1)."""
    c2w = mat(c2w_rowmajor) @ np.diag([1, -1, -1, 1.0])
    Xc = np.linalg.inv(c2w) @ np.r_[Xw, 1.0]
    fx, fy, cx, cy = K
    return np.array([fx * Xc[0] / Xc[2] + cx, fy * Xc[1] / Xc[2] + cy]), Xc[2]


def blender(blender_bin, *args):
    return run([blender_bin, "-b", "--factory-startup", "--python-exit-code", "1", *args])


def main():
    import argparse
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default=None)
    ap.add_argument("--blender", default=os.environ.get("BLENDER", "/usr/bin/blender"))
    a = ap.parse_args()
    work = Path(a.work or tempfile.mkdtemp(prefix="kitcheck_"))
    work.mkdir(parents=True, exist_ok=True)
    print("work dir:", work)
    proj = Path(run([PY, "-I", HERE / "make_kit_synthetic.py", work / "src"]).strip().splitlines()[-1])
    out = work / "out"
    print(run([PY, "-I", PIPE / "kit.py", proj, "-o", out, "--ingest-out", work / "src" / "ingest_out"]))
    kitd = out / "kit"
    kit = json.loads((kitd / "kit.json").read_text())
    els = json.loads((proj / "assets" / "room_20261217_150530" / "room" / "elements.json").read_text())["elements"]
    E = {e["id"]: e for e in els}
    desk_id = "desk_20261217_151002"
    obj = json.loads((proj / "assets" / desk_id / "object.json").read_text())
    box = obj["box"]

    print("kit.json")
    check(len(kit["walls"]) == 4 and len(kit["doors"]) == 1 and len(kit["windows"]) == 1 and len(kit["floor"]) == 1,
          "4 walls, 1 door, 1 window, 1 floor")
    check([o["id"] for o in kit["unscanned_objects"]] == ["OBJ-SOFA"], "table matched to the scanned desk, sofa unscanned")
    chair = next(o for o in kit["objects"] if o["asset"].startswith("chair"))
    check(chair["relocalized"] is False and chair["place"] is False and any("chair" in w for w in kit["warnings"]),
          "unrelocalized chair is listed, flagged, not placed")
    sofa_box = kit["unscanned_objects"][0]["box"]
    sT = mat(E["OBJ-SOFA"]["transform"])
    check(abs(sofa_box["size"][0] - 2.0) < 1e-6 and abs(sofa_box["size"][2] - 0.9) < 1e-6
          and -math.pi / 2 < sofa_box["yaw"] <= math.pi / 2, "RoomPlan sofa box: width >= depth, yaw wrapped")
    mats = kit["materials"]
    check(len(mats) == 1 and mats[0]["fitted"] and mats[0]["size_m"] == [0.3, 0.3]
          and all((kitd / p).exists() for p in mats[0]["maps"].values()), "fitted material maps copied, size_m read")
    check(all((kitd / p["file"]).exists() for p in kit["photos"]) and len(kit["photos"]) == 2 + 2 + 1 + 1 + 3,
          "reference photos linked into the kit")

    print("scan_mm.stl (object CAD frame, mm)")
    od = kitd / "objects" / desk_id
    V, N = read_stl(od / "scan_mm.stl")
    lo, hi = V.min(0), V.max(0)
    w, h, d = [s * 1000 for s in box["size"]]
    check(np.allclose(hi[:2] - lo[:2], [w, d], atol=1.0) and abs(lo[2]) < 1.0 and abs(hi[2] - (h + 20)) < 1.0,
          "bbox %s..%s ≈ ±%.0f, ±%.0f, z 0..%.0f (+20 marker)" % (lo.round(1), hi.round(1), w / 2, d / 2, h + 20))
    top = np.unique(V[V[:, 2] > h + 1], axis=0)
    check(len(top) and np.allclose(top[:, :2].mean(0), [400, -200], atol=1.0),
          "marker at box-local (+0.4, +0.2 depth) lands at CAD (400, −200): +X = local x, +Y = −local z")
    tri = V.reshape(-1, 3, 3)
    flat0 = (np.abs(tri[:, :, 2]) < 15).all(1)
    check(not flat0.any(), "support-plane triangles dropped (none left at z≈0)")
    print("  info triangles kept: %d" % len(tri))
    check(V[:, 0].max() < w / 2 + 31 and V[:, 1].max() < d / 2 + 31, "clutter outside the crop removed")
    for f in ("scan_mm.ply", "box.json", "README.txt", "photos.json"):
        check((od / f).exists(), "objects/<desk>/%s written" % f)

    # ---------------- Blender build + probe
    blend = out / "scene.blend"
    print(blender(a.blender, "--python", PIPE / "blender_build.py", "--", kitd, blend)[-600:])
    floor_y = E["FLOOR-1"]["transform"][7]
    wall_cs = [mat(E[k]["transform"])[:3, 3] for k in ("WALL-A", "WALL-B", "WALL-C", "WALL-D")]
    room_c = np.mean(wall_cs, 0)
    rays, ray_desc = [], []
    for i, k in enumerate(("WALL-A", "WALL-B", "WALL-C", "WALL-D")):
        T = mat(E[k]["transform"])
        tgt = T[:3, 3] - T[:3, 1] * 0.9                      # low on the wall, away from openings
        o = np.array([room_c[0], tgt[1], room_c[2]])
        rays.append({"object": "Wall %d" % (i + 1), "origin": list(bv(o)), "dir": list(bv(tgt - o))})
        ray_desc.append(("wall", k, tgt))
    for k, wname in (("DOOR-1", "Wall 1"), ("WIN-1", "Wall 3")):
        c = mat(E[k]["transform"])[:3, 3]
        o = np.array([room_c[0], c[1], room_c[2]])
        rays.append({"object": wname, "origin": list(bv(o)), "dir": list(bv(c - o))})
        ray_desc.append(("hole", k, c))
    pts_arkit = box_corners_arkit(box) + [mat(E["OBJ-SOFA"]["transform"])[:3, 3], np.asarray(box["center"])]
    spec = {"rays": rays, "points": [list(bv(p)) for p in pts_arkit]}
    (work / "spec.json").write_text(json.dumps(spec))

    def do_probe(blendfile, tag):
        pj = work / ("probe_%s.json" % tag)
        blender(a.blender, blendfile, "--python", Path(__file__).resolve(), "--", "--probe", work / "spec.json", pj)
        return json.loads(pj.read_text())
    P = do_probe(blend, "1")
    objs = P["objects"]
    print("scene")
    cols = {c for o in objs.values() for c in o["collections"]}
    check({"Architecture", "Openings", "Objects", "Fixtures", "Cameras", "Placeholders"} <= cols, "collections exist")
    for (kind, k, tgt), r in zip(ray_desc, P["rays"]):
        if kind == "wall":
            err = np.linalg.norm(np.asarray(r["loc"]) - bv(tgt)) if r["hit"] else 1e9
            check(err < 1e-3, "%s inner face on the RoomPlan plane (err %.2e m)" % (k, err))
        else:
            check(not r["hit"], "%s: ray through the centre passes the wall (boolean applied)" % k)
    for i, k in enumerate(("WALL-A", "WALL-B", "WALL-C", "WALL-D")):
        vz = np.asarray(objs["Wall %d" % (i + 1)]["verts"])[:, 2]
        check(abs(vz.min() - floor_y) < 1e-3 and abs(vz.max() - (floor_y + 2.6)) < 1e-3,
              "%s spans z %.4f..%.4f (floor %.4f, h 2.6)" % (k, vz.min(), vz.max(), floor_y))
        # thickness outward: every vertex is on the far side of the inner plane from the room centre
        T = mat(E[k]["transform"])
        n = T[:3, 2] * (1 if np.dot(T[:3, 2], T[:3, 3] - room_c) > 0 else -1)
        dist = (np.asarray(objs["Wall %d" % (i + 1)]["verts"]) - bv(T[:3, 3])) @ bv(n)
        check(dist.min() > -1e-4 and abs(dist.max() - 0.10) < 1e-4, "%s 10 cm thick, outward" % k)
    for i, k in enumerate(("WALL-A", "WALL-B", "WALL-C", "WALL-D")):
        m = np.asarray(objs["Wall %d" % (i + 1)]["matrix"])
        nz = bv(mat(E[k]["transform"])[:3, 2])
        check(abs(abs(m[:3, 2] @ nz) - 1) < 1e-6 and abs(m[2, 2]) < 1e-6,
              "%s object axes follow the wall (true-scale box-projected textures)" % k)
    check(len(objs["Wall 1"]["verts"]) > 8 and len(objs["Wall 3"]["verts"]) > 8, "door/window walls have extra vertices from the cut")
    check(any(o["props"].get("strata_kind") == "door" for o in objs.values()) and
          any(o["props"].get("strata_kind") == "window" for o in objs.values()), "door/window frame placeholders")
    fz = np.asarray(objs["Floor"]["verts"])
    check(np.allclose(fz[:, 2], floor_y, atol=1e-4) and len(fz) == 4, "floor polygon at floor height")
    check(abs(np.asarray(objs["Ceiling"]["verts"])[:, 2].mean() - (floor_y + 2.6)) < 1e-3, "ceiling at max wall height")

    desk = objs["Desk"]
    check("Objects" in desk["collections"] and desk["props"].get("source") == "placeholder", "Desk placeholder in Objects")
    exp = [bv(p) for p in box_corners_arkit(box)]
    errs = [nearest(desk["verts"], q) for q in exp]
    check(max(errs) < 1e-3, "Desk placeholder corners match the box incl. yaw sign (max err %.2e)" % max(errs))
    wrong = dict(box, yaw=-box["yaw"])
    check(max(nearest(desk["verts"], bv(q)) for q in box_corners_arkit(wrong)) > 0.05, "…and the mirrored yaw would not")
    sofa = next(o for o in objs.values() if o["props"].get("category") == "sofa")
    sd = E["OBJ-SOFA"]["dimensions"]
    sc = [sT @ np.array([sx * sd[0] / 2, sy * sd[1] / 2, sz * sd[2] / 2, 1]) for sx in (-1, 1) for sy in (-1, 1) for sz in (-1, 1)]
    check("Placeholders" in sofa["collections"] and max(nearest(sofa["verts"], bv(q[:3])) for q in sc) < 1e-3,
          "RoomPlan sofa placeholder matches the element's own box")
    check(not any("chair" in n.lower() or o["props"].get("strata_asset", "").startswith("chair") for n, o in objs.items()),
          "unrelocalized chair not placed")
    for f in kit["fixtures"]:
        ob = objs.get(f["name"])
        m = np.asarray(ob["matrix"]) if ob else None
        ok = ob is not None and np.linalg.norm(m[:3, 3] - bv(f["position"])) < 1e-4 and \
            np.linalg.norm(m[:3, 2] - bv(f["normal"]) / np.linalg.norm(f["normal"])) < 1e-4
        check(ok, "fixture %s at position, local z = normal" % f["name"])
    fm = next(iter(objs["Floor"]["materials"]), None)
    mi = P["materials"].get(fm, {})
    check(fm == "oak floor" and mi.get("fitted") and len(mi.get("images", [])) >= 3 and
          np.allclose(mi["scale"][:2], [1 / 0.3, 1 / 0.3]), "floor gets the fitted oak material at 0.3 m/tile")
    check(objs["Wall 1"]["materials"] == ["Placeholder grey"], "walls placeholder grey")

    print("cameras")
    photos = [p for p in kit["photos"] if p["in_project_frame"]]
    check(len(photos) == 9, "all 9 stills in the project frame (anchor room counts even with relocalized=false)")
    worst, nproj = 0.0, 0
    for p in photos:
        name = "%s/%s" % (p["asset"], Path(p["file"]).name)
        bp = P["proj"].get(name)
        if bp is None:
            check(False, "camera %s exists" % name)
            continue
        for X, b in zip(pts_arkit, bp):
            uv, z = pinhole(p["c2w"], p["K"], X)
            if z <= 0.05:
                continue
            nproj += 1
            worst = max(worst, float(np.linalg.norm(uv - np.asarray(b[:2]))))
    check(nproj > 30 and worst < 0.05, "Blender cameras reproduce the pinhole projection of %d points (worst %.4f px)" % (nproj, worst))

    # ---------------- drop-in model
    print("model drop-in")
    tris = box_tris((-w / 2, -d / 2, 0), (w / 2, d / 2, h)) + box_tris((370, -230, h), (430, -170, h + 30))
    yw = box["yaw"]
    exA = np.array([math.cos(yw), 0, -math.sin(yw)]); ezA = np.array([math.sin(yw), 0, math.cos(yw)])
    baseA = np.asarray(box["center"]) - np.array([0, box["size"][1] / 2, 0])
    mv = np.unique(np.asarray(tris).reshape(-1, 3), axis=0)
    expw = [bv(baseA + q[0] / 1000 * exA + q[2] / 1000 * np.array([0, 1.0, 0]) - q[1] / 1000 * ezA) for q in mv]
    vi = {tuple(v): i for i, v in enumerate(mv)}
    faces = [[vi[tuple(v)] for v in t] for t in np.asarray(tris)]
    for ext in ("stl", "obj", "ply"):
        mp = od / ("model." + ext)
        if ext == "stl":
            write_stl(mp, tris)
        elif ext == "obj":
            mp.write_text("".join("v %r %r %r\n" % tuple(v) for v in mv.tolist()) +
                          "".join("f %d %d %d\n" % tuple(i + 1 for i in f) for f in faces))
        else:
            mp.write_text("ply\nformat ascii 1.0\nelement vertex %d\nproperty float x\nproperty float y\nproperty float z\n"
                          "element face %d\nproperty list uchar int vertex_indices\nend_header\n" % (len(mv), len(faces)) +
                          "".join("%r %r %r\n" % tuple(v) for v in mv.tolist()) + "".join("3 %d %d %d\n" % tuple(f) for f in faces))
        blend2 = out / ("scene_model_%s.blend" % ext)
        extra = ["--render-check"] if ext == "stl" else []
        print(blender(a.blender, "--python", PIPE / "blender_build.py", "--", kitd, blend2, *extra)[-400:])
        P2 = do_probe(blend2, ext)
        desk2 = P2["objects"]["Desk"]
        check(desk2["props"].get("source") == "model" and desk2["props"].get("model") == mp.name,
              "Desk now comes from model.%s" % ext)
        e2 = max(nearest(desk2["verts"], q) for q in expw)
        check(e2 < 1e-3, "model.%s: every vertex lands at base + X·ex − Y·ez + Z·up (max err %.2e m)" % (ext, e2))
        mk = bv(baseA + 0.4 * exA + 0.2 * ezA + np.array([0, h / 1000 + 0.030, 0]))   # marker top face centre
        mverts = np.unique(np.round(np.asarray(desk2["verts"]), 6), axis=0)
        mtop = mverts[mverts[:, 2] > bv(baseA)[2] + h / 1000 + 0.001]
        check(len(mtop) and np.linalg.norm(mtop.mean(0) - mk) < 1e-3, "model.%s: asymmetric marker on the right corner" % ext)
        os.remove(mp)
        if ext == "stl":
            pngs = sorted(out.glob("scene_model_stl_check_*.png"))
            check(len(pngs) == 3 and all(p.stat().st_size > 100 for p in pngs), "render check wrote 3 PNGs")

    # ---------------- multi-body 3MF (ScanRuler export): boards with a deliberate 3 mm reveal
    print("3MF boards + grain UVs")
    def tri_mesh(lo, hi):
        t = box_tris(lo, hi)
        vs = np.unique(np.asarray(t).reshape(-1, 3), axis=0)
        ix = {tuple(v): i for i, v in enumerate(vs)}
        return vs, [[ix[tuple(v)] for v in tr] for tr in np.asarray(t)]
    # shelf: 800 (x) × 300 (y) × 18 (z) on top of a side panel 18 × 300 × 600, 3 mm reveal between them
    bodies = [("shelf", (-400, -150, 603), (400, 150, 621)), ("side", (-400, -150, 0), (-382, 150, 600))]
    objs_xml, items = "", ""
    for i, (nm, lo, hi) in enumerate(bodies):
        vs, fs = tri_mesh(lo, hi)
        objs_xml += ('<object id="%d" name="%s" type="model"><mesh><vertices>' % (i + 1, nm) +
                     "".join('<vertex x="%r" y="%r" z="%r"/>' % tuple(map(float, v)) for v in vs) + "</vertices><triangles>" +
                     "".join('<triangle v1="%d" v2="%d" v3="%d"/>' % tuple(f) for f in fs) + "</triangles></mesh></object>")
        items += '<item objectid="%d"/>' % (i + 1)
    import zipfile
    m3 = od / "model.3mf"
    with zipfile.ZipFile(m3, "w") as z:
        z.writestr("[Content_Types].xml", '<?xml version="1.0"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="model" ContentType="application/vnd.ms-package.3dmanufacturing-3dmodel+xml"/></Types>')
        z.writestr("3D/3dmodel.model", '<?xml version="1.0"?><model unit="millimeter" xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02"><resources>%s</resources><build>%s</build></model>' % (objs_xml, items))
    (od / "parts.json").write_text(json.dumps({"shelf": {"material": "oak floor"}}))
    blend3 = out / "scene_model_3mf.blend"
    print(blender(a.blender, "--python", PIPE / "blender_build.py", "--", kitd, blend3)[-300:])
    P3 = do_probe(blend3, "3mf")
    d3 = P3["objects"]["Desk"]
    up = d3.get("uv_parts", {})
    check(d3["props"].get("model") == "model.3mf" and len(up) == 2, "3MF bodies stay 2 separate parts (%d)" % len(up))
    if len(up) == 2:
        sh, sd = up["0"], up["1"]
        check(abs(sh["u_range"] - 0.8) < 1e-4 and abs(sh["v_range"] - 0.3) < 1e-4,
              "shelf UVs: grain (U) along its 0.8 m length, metres (u %.4f v %.4f)" % (sh["u_range"], sh["v_range"]))
        check(abs(sd["u_range"] - 0.6) < 1e-4 and abs(sd["v_range"] - 0.3) < 1e-4,
              "upright side UVs: grain (U) runs vertically along its 0.6 m height (u %.4f v %.4f)" % (sd["u_range"], sd["v_range"]))
        check(sh["materials"] == ["oak floor"] and "oak floor" not in sd["materials"],
              "parts.json puts oak only on the shelf (%s / %s)" % (sh["materials"], sd["materials"]))
    zs = sorted({round(v[2], 4) for v in d3["verts"]})
    check(any(abs(b - a_ - 0.003) < 1e-4 for a_, b in zip(zs, zs[1:])), "3 mm reveal between the boards preserved")
    os.remove(m3); os.remove(od / "parts.json")

    print("\n%s (%d failures)" % ("PASS" if not FAILS else "FAIL", len(FAILS)))
    sys.exit(1 if FAILS else 0)


if __name__ == "__main__":
    main()
