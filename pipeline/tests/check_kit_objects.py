#!/usr/bin/env python3
"""End-to-end: a project with
  - "lamp": a quick LiDAR object scan (scene mesh + seed, no box) AND an Object Capture model given in
    its own frame (turned 137 deg, moved, raised) as model_oc.usdz
  - "chair": a quick LiDAR scan only (seed, no box)
-> kit.py cuts both out of their scans, registers the lamp's detailed model onto its scan and writes
   detail.obj -> blender_build.py imports it textured at the right place.

    check_kit_objects.py [--work DIR] [--blender blender]
"""
import argparse, json, math, os, shutil, struct, subprocess, sys, tempfile
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
PIPE = HERE.parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(PIPE))
import check_objects as co  # noqa: E402
import objects as ob  # noqa: E402


def write_ply(path, V, F):
    path.parent.mkdir(parents=True, exist_ok=True)
    with open(path, "wb") as f:
        f.write(("ply\nformat binary_little_endian 1.0\nelement vertex %d\nproperty float x\nproperty float y\n"
                 "property float z\nelement face %d\nproperty list uchar int vertex_indices\nend_header\n"
                 % (len(V), len(F))).encode())
        f.write(np.asarray(V, "<f4").tobytes())
        rec = np.zeros(len(F), np.dtype([("n", "u1"), ("i", "<i4", 3)]))
        rec["n"] = 3
        rec["i"] = F
        f.write(rec.tobytes())


def write_obj(path, V, F):
    with open(path, "w") as f:
        for v in V:
            f.write("v %.6f %.6f %.6f\n" % tuple(v))
        for t in F:
            f.write("f %d %d %d\n" % tuple(t + 1))


def asset(root, aid, kind, name, extra):
    d = root / "assets" / aid
    d.mkdir(parents=True, exist_ok=True)
    cap = {"name": name, "started": "2026-12-17T10:00:00Z", "profile": kind, "finished": True,
           "project": {"id": "p", "asset": aid, "kind": kind, "name": name, "relocalized": True,
                       "anchor": "room", "session_to_project": np.eye(4).reshape(-1).tolist()}}
    (d / "capture.json").write_text(json.dumps(cap))
    for k, v in extra.items():
        (d / k).write_text(json.dumps(v))
    return d


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--work", default=None)
    ap.add_argument("--blender", default=shutil.which("blender"))
    a = ap.parse_args()
    work = Path(a.work or tempfile.mkdtemp(prefix="kitobj_"))
    if work.exists():
        shutil.rmtree(work)
    root = work / "proj"
    (root / "assets").mkdir(parents=True)
    (V, F), L_true = co.scene()
    (root / "project.json").write_text(json.dumps({"format": "strata-project", "version": 1, "id": "p", "name": "T",
                                                   "created": "2026-12-17T10:00:00Z", "anchor": "room", "assets": []}))
    asset(root, "room", "room", "Room", {})
    lamp = asset(root, "lamp", "object", "Lamp",
                 {"object.json": {"category": "lamp", "box": None, "extract": "later",
                                  "seed": (L_true["base"] + [0, 0.10, 0]).tolist()}})
    write_ply(lamp / "mesh" / "mesh.ply", V, F)
    # the detailed model, in its own frame
    MV, MF = co.L_shape(np.zeros(3), 0.0, 0.01)
    MV = MV @ ob.rot_y(math.radians(137)).T + np.array([3.0, 1.2, -5.0])
    write_obj(work / "oc.obj", MV, MF)
    (lamp / "object").mkdir(exist_ok=True)
    # a textured model, as Object Capture makes: UVs + an image texture, exported to USDZ
    import zlib
    w = h = 16
    rows = []
    for y in range(h):
        row = bytearray([0])
        for x in range(w):
            row += bytes([(x * 16) % 256, (y * 16) % 256, 180])
        rows.append(bytes(row))
    def chunk(t, d):
        return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xffffffff)
    png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
           + chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))
    (work / "tex.png").write_bytes(png)
    script = (
        "import bpy\n"
        "bpy.ops.wm.read_factory_settings(use_empty=True)\n"
        "bpy.ops.wm.obj_import(filepath=%r, forward_axis='NEGATIVE_Z', up_axis='Y')\n"
        "ob = bpy.context.selected_objects[0]\n"
        "bpy.context.view_layer.objects.active = ob\n"
        "bpy.ops.object.mode_set(mode='EDIT'); bpy.ops.mesh.select_all(action='SELECT')\n"
        "bpy.ops.uv.smart_project(); bpy.ops.object.mode_set(mode='OBJECT')\n"
        "m = bpy.data.materials.new('oc_mat'); m.use_nodes = True\n"
        "bs = next(n for n in m.node_tree.nodes if n.type == 'BSDF_PRINCIPLED')\n"
        "tx = m.node_tree.nodes.new('ShaderNodeTexImage'); tx.image = bpy.data.images.load(%r)\n"
        "m.node_tree.links.new(tx.outputs['Color'], bs.inputs['Base Color'])\n"
        "ob.data.materials.append(m)\n"
        "bpy.ops.wm.usd_export(filepath=%r)\n"
        % (str(work / "oc.obj"), str(work / "tex.png"), str(lamp / "object" / "model_oc.usdz")))
    r = subprocess.run([a.blender, "-b", "--factory-startup", "--python-exit-code", "1", "--python-expr", script],
                       capture_output=True, text=True)
    if not (lamp / "object" / "model_oc.usdz").exists():
        print(r.stdout[-1500:], r.stderr[-1500:])
        sys.exit("couldn't make the test USDZ")
    chair = asset(root, "chair", "object", "Chair",
                  {"object.json": {"category": "chair", "box": None, "extract": "later", "seed": [-1.2, 0.7, -1.6]}})
    write_ply(chair / "mesh" / "mesh.ply", V, F)

    out = work / "out"
    r = subprocess.run([sys.executable, str(PIPE / "kit.py"), str(root), "-o", str(out)], capture_output=True, text=True)
    print(r.stdout[-1500:], r.stderr[-1500:])
    kit = json.loads((out / "kit" / "kit.json").read_text())
    objs = {o["asset"]: o for o in kit["objects"]}
    fails = []

    def check(name, cond, detail):
        print(("  ok   " if cond else "  FAIL ") + name + " (" + detail + ")")
        if not cond:
            fails.append(name)

    lb, cb = objs["lamp"].get("box"), objs["chair"].get("box")
    check("lamp placed", bool(objs["lamp"].get("place")) and lb is not None, str(objs["lamp"].get("fit_source")))
    check("lamp detail.obj written", (out / "kit" / "objects" / "lamp" / "detail.obj").exists(),
          json.dumps(objs["lamp"].get("detail_registration")))
    od = out / "kit" / "objects" / "lamp"
    imgs = [f.name for f in od.iterdir() if f.suffix.lower() in (".png", ".jpg", ".jpeg")]
    check("lamp texture beside detail.obj", any(f.suffix == ".mtl" for f in od.iterdir()) and bool(imgs), str(imgs))
    check("chair cut out of its scan", bool(objs["chair"].get("place")) and cb is not None
          and abs(cb["size"][1] - 0.9) < 0.04, str(cb and np.round(cb["size"], 3)))
    if lb:
        c = np.array([lb["center"][0], lb["center"][2]])
        check("lamp box centre", np.linalg.norm(c - L_true["base"][[0, 2]]) < 0.04, str(np.round(c, 3)))

    # Blender: the textured detailed model's vertices land on the true L (ARKit (x,y,z) -> Blender (x,-z,y))
    if a.blender and (out / "kit" / "objects" / "lamp" / "detail.obj").exists():
        probe = work / "probe.json"
        code = ("import bpy, json\n"
                "ob = next(o for o in bpy.data.objects if o.get('strata_asset') == 'lamp')\n"
                "vs = [list(ob.matrix_world @ v.co) for v in ob.data.vertices]\n"
                "imgs = [n.image.name for m in ob.data.materials if m and m.use_nodes for n in m.node_tree.nodes if n.type == 'TEX_IMAGE' and n.image]\n"
                "json.dump({'source': ob.get('source'), 'verts': vs, 'images': imgs}, open(%r, 'w'))\n" % str(probe))
        blend = work / "room.blend"
        r = subprocess.run([a.blender, "-b", "--factory-startup", "--python-exit-code", "1", "--python",
                            str(PIPE / "blender_build.py"), "--", str(out / "kit"), str(blend)], capture_output=True, text=True)
        if r.returncode:
            print(r.stdout[-2000:], r.stderr[-2000:])
        r2 = subprocess.run([a.blender, "-b", str(blend), "--python-expr", code], capture_output=True, text=True)
        if probe.exists():
            pr = json.loads(probe.read_text())
            Vb = np.asarray(pr["verts"])
            Va = np.stack([Vb[:, 0], Vb[:, 2], -Vb[:, 1]], 1)            # Blender -> ARKit
            truth, _ = co.L_shape(L_true["base"], L_true["yaw"], 0.01)
            g = ob.Grid(truth, 0.05)
            d, _ = g.nearest(Va, 0.2)
            check("Blender: detailed lamp on the true L", np.median(d) < 0.02 and pr["source"] == "object-capture",
                  "median %.3f m, source %s" % (np.median(d), pr["source"]))
            check("Blender: detailed lamp keeps its texture", bool(pr.get("images")), str(pr.get("images")))
        else:
            check("Blender probe ran", False, (r2.stderr or r2.stdout)[-600:])
    print("\nPASS" if not fails else "\nFAIL: " + ", ".join(fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
