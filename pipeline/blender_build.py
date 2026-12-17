"""Deterministic Blender scene from a room kit (kit.py output).

    blender -b --factory-startup --python-exit-code 1 --python blender_build.py -- KIT_DIR OUT.blend [--render-check]

No free-form modelling: everything comes from kit.json. Agents improve the scene only by dropping
model.(3mf|stl|obj|glb|ply) files (+ optional parts.json) into KIT_DIR/objects/<asset>/ (object CAD frame, millimetres; see kit.py)
and re-running this script.

Axes: ARKit world (x, y, z) metres, +Y up → Blender (x, −z, y), Z up. ARKit cameras (+x right, +y up,
looking down −z) already use Blender's camera convention, so camera matrix_world = A · c2w.
"""
import json, math, os, sys
from pathlib import Path

import bpy
import bmesh
from mathutils import Matrix, Vector

WALL_T = 0.10            # wall thickness, outward from the room
FRAME_W = 0.05           # placeholder door/window frame width
COLLECTIONS = ("Architecture", "Openings", "Objects", "Fixtures", "Cameras", "Placeholders")
A = Matrix(((1, 0, 0, 0), (0, 0, -1, 0), (0, 1, 0, 0), (0, 0, 0, 1)))     # ARKit → Blender


def bv(p):
    return Vector((p[0], -p[2], p[1]))


def m4(rowmajor):
    r = list(rowmajor)
    return Matrix([r[0:4], r[4:8], r[8:12], r[12:16]])


def log(*a):
    print("[blender_build]", *a, flush=True)


# ---------------------------------------------------------------- scene helpers

def reset_scene():
    for o in list(bpy.data.objects):
        bpy.data.objects.remove(o, do_unlink=True)
    for coll in (bpy.data.meshes, bpy.data.materials, bpy.data.cameras, bpy.data.lights, bpy.data.images):
        for d in list(coll):
            if d.users == 0:
                coll.remove(d)
    for c in list(bpy.data.collections):
        bpy.data.collections.remove(c)
    cols = {}
    for n in COLLECTIONS:
        c = bpy.data.collections.new(n)
        bpy.context.scene.collection.children.link(c)
        cols[n] = c
    return cols


# ---------------------------------------------------------------- per-part UVs (grain-aware)
#
# Every mesh gets a UV map "strata_uv" in METRES, computed per part (a connected piece, or a named
# 3MF body): the part's longest box axis is its grain direction L, the shortest its thickness T.
# A face projects onto the two part axes it is most parallel to, with L always on U when present.
# So a board's faces and edges show grain along the board, its ends show end grain, and a
# material's maps (fitted with grain along texture X) tile at true scale (mapping scale 1/size_m).
# Deliberate gaps between boards keep parts separate, so each board gets its own orientation.

PART_LAYER = "strata_part"


def bm_parts(bm):
    """Face lists of the mesh's parts: the int face layer PART_LAYER if present, else connected pieces."""
    bm.faces.ensure_lookup_table()
    lay = bm.faces.layers.int.get(PART_LAYER)
    if lay is not None:
        parts = {}
        for f in bm.faces:
            parts.setdefault(f[lay], []).append(f)
        return [parts[k] for k in sorted(parts)]
    seen, parts = set(), []
    for f0 in bm.faces:
        if f0.index in seen:
            continue
        stack, comp = [f0], []
        seen.add(f0.index)
        while stack:
            f = stack.pop()
            comp.append(f)
            for e in f.edges:
                for g in e.link_faces:
                    if g.index not in seen:
                        seen.add(g.index)
                        stack.append(g)
        parts.append(comp)
    return parts


def part_axes(faces, grain=None):
    """(L, W, T) unit axes of a part from its axis-aligned extents in the object frame.
    `grain` ("x"|"y"|"z") forces L."""
    vs = {v for f in faces for v in f.verts}
    lo = [min(v.co[i] for v in vs) for i in range(3)]
    hi = [max(v.co[i] for v in vs) for i in range(3)]
    ext = [hi[i] - lo[i] for i in range(3)]
    order = sorted(range(3), key=lambda i: -ext[i])
    if grain in ("x", "y", "z"):
        g = "xyz".index(grain)
        order = [g] + [i for i in order if i != g]
    E = [Vector([1.0 if j == i else 0.0 for j in range(3)]) for i in range(3)]
    return E[order[0]], E[order[1]], E[order[2]]


def add_uvs(bm, grains=None):
    """Writes the metre-scale, grain-aware UV layer "strata_uv". `grains`: {part index: axis}."""
    uv = bm.loops.layers.uv.get("strata_uv") or bm.loops.layers.uv.new("strata_uv")
    bm.normal_update()
    for k, faces in enumerate(bm_parts(bm)):
        L, W, T = part_axes(faces, (grains or {}).get(k))
        for f in faces:
            n = f.normal
            dl, dw, dt = abs(n.dot(L)), abs(n.dot(W)), abs(n.dot(T))
            if dt >= dl and dt >= dw:
                a, b = L, W            # broad face: grain along U
            elif dw >= dl:
                a, b = L, T            # long edge: grain along U
            else:
                a, b = W, T            # end grain
            for lp in f.loops:
                lp[uv].uv = (lp.vert.co.dot(a), lp.vert.co.dot(b))


def mesh_object(name, bm, coll, matrix=None, props=None, grains=None):
    me = bpy.data.meshes.new(name)
    bm.normal_update()
    add_uvs(bm, grains)
    bm.to_mesh(me)
    bm.free()
    ob = bpy.data.objects.new(name, me)
    coll.objects.link(ob)
    if matrix is not None:
        ob.matrix_world = matrix
    for k, v in (props or {}).items():
        ob[k] = v
    return ob


def bm_prism(outline, offset):
    """Solid from a planar polygon (list of Vector) extruded by vector `offset`."""
    bm = bmesh.new()
    a = [bm.verts.new(p) for p in outline]
    b = [bm.verts.new(p + offset) for p in outline]
    bm.faces.new(a)
    bm.faces.new(list(reversed(b)))
    n = len(outline)
    for i in range(n):
        j = (i + 1) % n
        bm.faces.new((a[i], a[j], b[j], b[i]))
    bmesh.ops.recalc_face_normals(bm, faces=bm.faces)
    return bm


def bm_box(lo, hi, bm=None):
    bm = bm or bmesh.new()
    vs = [bm.verts.new((x, y, z)) for x in (lo[0], hi[0]) for y in (lo[1], hi[1]) for z in (lo[2], hi[2])]
    for f in ((0, 1, 3, 2), (4, 6, 7, 5), (0, 4, 5, 1), (2, 3, 7, 6), (0, 2, 6, 4), (1, 5, 7, 3)):
        bm.faces.new([vs[i] for i in f])
    return bm


def apply_modifiers(ob):
    dg = bpy.context.evaluated_depsgraph_get()
    ev = ob.evaluated_get(dg)
    me = bpy.data.meshes.new_from_object(ev)
    old = ob.data
    ob.modifiers.clear()
    ob.data = me
    if old.users == 0:
        bpy.data.meshes.remove(old)


def hull2d(pts):
    pts = sorted(set(pts))
    if len(pts) < 3:
        return pts

    def cross(o, a, b):
        return (a[0] - o[0]) * (b[1] - o[1]) - (a[1] - o[1]) * (b[0] - o[0])
    lo, up = [], []
    for p in pts:
        while len(lo) >= 2 and cross(lo[-2], lo[-1], p) <= 0:
            lo.pop()
        lo.append(p)
    for p in reversed(pts):
        while len(up) >= 2 and cross(up[-2], up[-1], p) <= 0:
            up.pop()
        up.append(p)
    return lo[:-1] + up[:-1]


# ---------------------------------------------------------------- architecture

def el_axes(e):
    """Element transform in Blender coordinates: (origin, x axis, y axis, z axis) as Vectors."""
    T = A @ m4(e["transform"])
    return T.translation.copy(), T.col[0].xyz.normalized(), T.col[1].xyz.normalized(), T.col[2].xyz.normalized(), T


def build_walls(kit, cols):
    walls = kit.get("walls", [])
    if not walls:
        return [], None, None
    cen = sum((el_axes(w)[0] for w in walls), Vector()) / len(walls)
    obs, tops, bottoms = [], [], []
    for i, w in enumerate(walls):
        o, ex, ey, ez, T = el_axes(w)
        wd, ht = w["dimensions"][0], w["dimensions"][1]
        side = 1.0 if ez.dot(o - cen) >= 0 else -1.0             # +1: local +z points out of the room
        out = ez * side
        # mesh in element-local coordinates (object axes = wall axes, so box-projected textures stay true-scale)
        if len(w.get("polygon") or []) >= 3:
            outline = [Vector((p[0], p[1], 0.0)) for p in w["polygon"]]
        else:
            x0, x1 = -wd / 2 - WALL_T, wd / 2 + WALL_T        # run past the corner so walls close
            outline = [Vector(v) for v in ((x0, -ht / 2, 0), (x1, -ht / 2, 0), (x1, ht / 2, 0), (x0, ht / 2, 0))]
        name = "Wall %d" % (i + 1)
        R = Matrix((ex, ey, ez)).transposed().to_4x4()
        ob = mesh_object(name, bm_prism(outline, Vector((0, 0, side * WALL_T))), cols["Architecture"],
                         Matrix.Translation(o) @ R, {"strata_id": w["id"] or "", "strata_kind": "wall"})
        ob["inner_normal"] = list(-out)
        obs.append(ob)
        tops.append(o.z + ht / 2)
        bottoms.append((o - ex * wd / 2 - ey * ht / 2, o + ex * wd / 2 - ey * ht / 2))
    return obs, max(tops), bottoms


def build_openings(kit, cols, walls):
    by_id = {w.get("strata_id"): w for w in walls}
    n = 0
    for group in ("doors", "windows", "openings"):
        for e in kit.get(group, []):
            n += 1
            o, ex, ey, ez, T = el_axes(e)
            wd, ht = e["dimensions"][0], e["dimensions"][1]
            kind = e.get("kind") or group[:-1]
            name = "%s %d (%s)" % (kind.capitalize(), n, e.get("category") or kind)
            targets = [by_id[e["parent"]]] if e.get("parent") in by_id else \
                [w for w in walls if abs((o - w.matrix_world.translation).dot(Vector(w["inner_normal"]))) < 0.3]
            # cutter: overshoots the wall thickness, and the floor for doors (no coplanar faces)
            ext = 0.05 if kind == "door" else 0.0
            cut_bm = bm_box((-wd / 2, -ht / 2 - ext, -0.5), (wd / 2, ht / 2, 0.5))
            cutter = mesh_object(name + " cutter", cut_bm, cols["Openings"], T)
            for w in targets:
                mod = w.modifiers.new("cut " + name, "BOOLEAN")
                mod.operation = "DIFFERENCE"
                mod.object = cutter
                apply_modifiers(w)
            bpy.data.objects.remove(cutter, do_unlink=True)
            # placeholder frame: jambs + head (+ sill for windows), wall-deep
            fd = WALL_T + 0.02
            bm = bmesh.new()
            fw = FRAME_W
            bm_box((-wd / 2 - fw, -ht / 2, -fd), (-wd / 2, ht / 2 + fw, fd), bm)
            bm_box((wd / 2, -ht / 2, -fd), (wd / 2 + fw, ht / 2 + fw, fd), bm)
            bm_box((-wd / 2, ht / 2, -fd), (wd / 2, ht / 2 + fw, fd), bm)
            if kind != "door":
                bm_box((-wd / 2 - fw, -ht / 2 - fw, -fd), (wd / 2 + fw, -ht / 2, fd), bm)
            mesh_object(name, bm, cols["Openings"], T,
                        {"strata_id": e.get("id") or "", "strata_kind": kind, "width": wd, "height": ht,
                         "cut_walls": ",".join(w.name for w in targets)})


def build_floor_ceiling(kit, cols, top, bottoms):
    pts = None
    floors = kit.get("floor", [])
    if floors:
        f = floors[0]
        if len(f.get("polygon_world") or []) >= 3:
            pts = [bv(p) for p in f["polygon_world"]]
        else:
            o, ex, ey, ez, T = el_axes(f)
            dx, dy = f["dimensions"][0] / 2, f["dimensions"][1] / 2
            pts = [T @ Vector(v) for v in ((-dx, -dy, 0), (dx, -dy, 0), (dx, dy, 0), (-dx, dy, 0))]
    if pts is None and bottoms:
        flat = [p for pair in bottoms for p in pair]
        z = sum(p.z for p in flat) / len(flat)
        pts = [Vector((x, y, z)) for x, y in hull2d([(round(p.x, 6), round(p.y, 6)) for p in flat])]
    if not pts:
        return []
    z = sum(p.z for p in pts) / len(pts)
    ring = [Vector((p.x, p.y, z)) for p in pts]
    # counter-clockwise seen from above → floor normal +Z
    area = sum(ring[i].x * ring[(i + 1) % len(ring)].y - ring[(i + 1) % len(ring)].x * ring[i].y for i in range(len(ring)))
    if area < 0:
        ring.reverse()
    c = sum(ring, Vector()) / len(ring)
    out = []
    for name, h, flip in (("Floor", z, False), ("Ceiling", top, True)):
        if h is None:
            continue
        bm = bmesh.new()
        vs = [bm.verts.new((p.x - c.x, p.y - c.y, 0.0)) for p in (reversed(ring) if flip else ring)]
        bm.faces.new(vs)
        out.append(mesh_object(name, bm, cols["Architecture"], Matrix.Translation((c.x, c.y, h)),
                               {"strata_kind": name.lower()}))
    return out


# ---------------------------------------------------------------- objects

def box_matrix(box):
    """Blender matrix of the object CAD frame: base centre, rotation_euler.z = yaw."""
    c = box["center"]
    base = bv((c[0], c[1] - box["size"][1] / 2, c[2]))
    return Matrix.Translation(base) @ Matrix.Rotation(box["yaw"], 4, "Z")


def placeholder_mesh(box):
    w, h, d = box["size"]
    return bm_box((-w / 2, -d / 2, 0), (w / 2, d / 2, h))


def read_3mf(path):
    """Minimal 3MF reader: [(name, verts, tris)] per build item / object, transforms applied, file units → mm."""
    import zipfile
    import xml.etree.ElementTree as ET
    z = zipfile.ZipFile(path)
    model_name = next(n for n in z.namelist() if n.lower().endswith(".model") and "3d/" in n.lower())
    root = ET.fromstring(z.read(model_name))
    ns = root.tag[: root.tag.index("}") + 1] if root.tag.startswith("{") else ""
    unit = {"micron": 0.001, "millimeter": 1.0, "centimeter": 10.0, "inch": 25.4, "foot": 304.8,
            "meter": 1000.0}.get(root.get("unit", "millimeter"), 1.0)

    def tf(attr):
        if not attr:
            return Matrix.Identity(4)
        v = [float(x) for x in attr.split()]
        return Matrix(((v[0], v[3], v[6], v[9]), (v[1], v[4], v[7], v[10]), (v[2], v[5], v[8], v[11]), (0, 0, 0, 1)))
    objs = {o.get("id"): o for o in root.iter(ns + "object")}

    def emit(oid, M, name, out):
        o = objs[oid]
        mesh = o.find(ns + "mesh")
        nm = o.get("name") or name
        if mesh is not None:
            vs = [(M @ Vector((float(v.get("x")), float(v.get("y")), float(v.get("z"))))) * unit
                  for v in mesh.find(ns + "vertices").iter(ns + "vertex")]
            ts = [(int(t.get("v1")), int(t.get("v2")), int(t.get("v3"))) for t in mesh.find(ns + "triangles").iter(ns + "triangle")]
            out.append((nm, vs, ts))
        comps = o.find(ns + "components")
        if comps is not None:
            for c in comps.iter(ns + "component"):
                emit(c.get("objectid"), M @ tf(c.get("transform")), nm, out)
    out = []
    build = root.find(ns + "build")
    for i, it in enumerate(build.iter(ns + "item") if build is not None else []):
        emit(it.get("objectid"), tf(it.get("transform")), "part %d" % (i + 1), out)
    return out


def import_model(path, box):
    """Import model.* (object CAD frame), return (bmesh in metres, unit scale, part names or None).
    3MF bodies stay separate named parts (ScanRuler exports one body per board); other formats are
    split into connected pieces later."""
    ext = path.suffix.lower()
    if ext == ".3mf":
        bm = bmesh.new()
        lay = bm.faces.layers.int.new(PART_LAYER)
        names = []
        for k, (nm, vs, ts) in enumerate(read_3mf(path)):
            bv_ = [bm.verts.new(v * 0.001) for v in vs]
            for t in ts:
                try:
                    f = bm.faces.new((bv_[t[0]], bv_[t[1]], bv_[t[2]]))
                    f[lay] = k
                except ValueError:
                    pass                         # duplicate face
            names.append(nm)
        if not bm.verts:
            raise ValueError("model has no mesh")
        return bm, 0.001, names
    before = set(bpy.data.objects)
    if ext == ".stl":
        bpy.ops.wm.stl_import(filepath=str(path), forward_axis="Y", up_axis="Z")
    elif ext == ".ply":
        bpy.ops.wm.ply_import(filepath=str(path), forward_axis="Y", up_axis="Z")
    elif ext == ".obj":
        bpy.ops.wm.obj_import(filepath=str(path), forward_axis="Y", up_axis="Z")
    elif ext in (".glb", ".gltf"):
        bpy.ops.import_scene.gltf(filepath=str(path))   # glTF is Y-up; the importer converts to Z-up
    else:
        raise ValueError("unsupported model format %s" % ext)
    new = [o for o in bpy.data.objects if o not in before]
    bm = bmesh.new()
    for o in new:
        if o.type == "MESH":
            me = o.data.copy()
            me.transform(o.matrix_world)
            bm.from_mesh(me)
            bpy.data.meshes.remove(me)
    for o in new:
        bpy.data.objects.remove(o, do_unlink=True)
    if not bm.verts:
        raise ValueError("model has no mesh")
    ext_max = max(max(v.co[i] for v in bm.verts) - min(v.co[i] for v in bm.verts) for i in range(3))
    # model files are millimetres by contract; a model whose extent is metre-sized is taken as metres
    s = 0.001 if ext_max > 20 * max(box["size"]) else 1.0
    bmesh.ops.scale(bm, vec=(s, s, s), verts=bm.verts)
    return bm, s, None


def import_detail(path, o, box, col, props):
    """detail.obj (object CAD frame, mm, with .mtl + textures) as one textured object at the box."""
    before = set(bpy.data.objects)
    bpy.ops.wm.obj_import(filepath=str(path), forward_axis="Y", up_axis="Z")
    new = [x for x in bpy.data.objects if x not in before and x.type == "MESH"]
    if not new:
        raise ValueError("detail.obj has no mesh")
    if len(new) > 1:
        bpy.ops.object.select_all(action="DESELECT")
        for x in new:
            x.select_set(True)
        bpy.context.view_layer.objects.active = new[0]
        bpy.ops.object.join()
    ob = new[0]
    ob.name = o.get("name") or o["asset"]
    ob.matrix_world = box_matrix(box) @ Matrix.Scale(0.001, 4) @ ob.matrix_world
    for c in list(ob.users_collection):
        c.objects.unlink(ob)
    col.objects.link(ob)
    props = dict(props, source="object-capture", model=path.name)
    for k, v in props.items():
        ob[k] = v
    return ob


def build_objects(kit, kit_dir, cols):
    placed = {}
    for o in kit.get("objects", []):
        if not o.get("place") or not o.get("box"):
            continue
        box = o["box"]
        od = kit_dir / "objects" / o["asset"]
        model = next((od / ("model." + e) for e in ("3mf", "stl", "obj", "glb", "gltf", "ply") if (od / ("model." + e)).exists()), None)
        props = {"strata_asset": o["asset"], "category": o.get("category") or "", "source": "placeholder"}
        detail = kit_dir / o["detail_model"] if o.get("detail_model") else None
        if model is None and detail is not None and detail.exists():
            # Object Capture model registered onto the scan by kit.py: keep its own textures
            try:
                placed[o["asset"]] = import_detail(detail, o, box, cols["Objects"], props)
                continue
            except Exception as ex:
                log("detailed model import failed for %s: %s" % (o["asset"], ex))
        bm, names = None, None
        if model is not None:
            try:
                bm, s, names = import_model(model, box)
                props.update(source="model", model=str(model.name), model_unit_scale=s)
            except Exception as ex:
                log("model import failed for %s: %s" % (o["asset"], ex))
        if bm is None:
            bm = placeholder_mesh(box)
        # parts.json (optional, written by the modelling agent): {"<part name or index>": {"material": "...", "grain": "x|y|z"}}
        pj = {}
        if (od / "parts.json").exists():
            try:
                pj = json.loads((od / "parts.json").read_text())
            except ValueError as ex:
                log("bad parts.json for %s: %s" % (o["asset"], ex))
        nparts = len(bm_parts(bm))
        pnames = names if names and len(names) == nparts else ["part %d" % (k + 1) for k in range(nparts)]
        spec = [pj.get(pnames[k]) or pj.get(str(k)) or {} for k in range(nparts)]
        grains = {k: sp["grain"] for k, sp in enumerate(spec) if sp.get("grain")}
        lay = bm.faces.layers.int.get(PART_LAYER) or bm.faces.layers.int.new(PART_LAYER)
        for k, faces in enumerate(bm_parts(bm)):
            for f in faces:
                f[lay] = k
        props["strata_parts"] = json.dumps([{"name": pnames[k], **spec[k]} for k in range(nparts)])
        ob = mesh_object(o.get("name") or o["asset"], bm, cols["Objects"], box_matrix(box), props, grains)
        placed[o["asset"]] = ob
    for i, r in enumerate(kit.get("unscanned_objects", [])):
        mesh_object("%s (RoomPlan %d)" % (r.get("category") or "object", i + 1), placeholder_mesh(r["box"]),
                    cols["Placeholders"], box_matrix(r["box"]),
                    {"strata_id": r.get("id") or "", "category": r.get("category") or "", "source": "roomplan"})
    return placed


def build_fixtures(kit, cols):
    for f in kit.get("fixtures", []):
        if not f.get("place"):
            continue
        n = bv(f.get("normal") or (0, 1, 0))
        n = n.normalized() if n.length > 1e-6 else Vector((0, 0, 1))
        bm = bmesh.new()
        bmesh.ops.create_cone(bm, cap_ends=True, segments=24, radius1=0.05, radius2=0.05, depth=0.02)
        bmesh.ops.translate(bm, vec=(0, 0, 0.01), verts=bm.verts)        # base on the surface
        R = Vector((0, 0, 1)).rotation_difference(n).to_matrix().to_4x4()
        mesh_object(f.get("name") or f["asset"], bm, cols["Fixtures"], Matrix.Translation(bv(f["position"])) @ R,
                    {"strata_asset": f["asset"], "category": f.get("category") or ""})


# ---------------------------------------------------------------- materials

def sock(sockets, ident):
    return next((s for s in sockets if s.identifier == ident), None) or next(s for s in sockets if s.name == ident)


def grey_material():
    m = bpy.data.materials.new("Placeholder grey")
    m.use_nodes = True
    b = next(n for n in m.node_tree.nodes if n.type == "BSDF_PRINCIPLED")
    sock(b.inputs, "Base Color").default_value = (0.6, 0.6, 0.6, 1)
    sock(b.inputs, "Roughness").default_value = 0.7
    return m


def fitted_material(ent, kit_dir):
    m = bpy.data.materials.new(ent.get("label") or ent["asset"])
    m.use_nodes = True
    nt = m.node_tree
    b = next(n for n in nt.nodes if n.type == "BSDF_PRINCIPLED")
    m["strata_asset"] = ent["asset"]
    if not ent.get("fitted"):
        sock(b.inputs, "Base Color").default_value = (0.5, 0.5, 0.5, 1)
        m["fitted"] = False
        return m
    size = ent.get("size_m") or [1.0, 1.0]
    uvn = nt.nodes.new("ShaderNodeUVMap")
    uvn.uv_map = "strata_uv"
    mp = nt.nodes.new("ShaderNodeMapping")
    # strata_uv is in metres with U along each part's grain; one texture tile = size_m (grain along X)
    sock(mp.inputs, "Scale").default_value = (1.0 / size[0], 1.0 / size[1], 1.0)
    # extra turn of the pattern chosen in the phone's material preview (look.json "rotation"). The phone
    # turns texture coordinates by +rotation in image space (v down, SceneKit contentsTransform); Blender's
    # UV space has v up, so the same turn of the coordinates is -rotation here.
    turn = float((ent.get("look") or {}).get("rotation_deg") or 0.0)
    if turn:
        sock(mp.inputs, "Rotation").default_value = (0.0, 0.0, math.radians(-turn))
        m["turn_deg"] = turn
    nt.links.new(sock(uvn.outputs, "UV"), sock(mp.inputs, "Vector"))
    m["size_m"] = list(size)
    m["fitted"] = True

    def tex(key, noncolor):
        p = kit_dir / ent["maps"][key]
        t = nt.nodes.new("ShaderNodeTexImage")
        t.image = bpy.data.images.load(str(p), check_existing=True)
        if noncolor:
            try:
                t.image.colorspace_settings.is_data = True
            except Exception:
                pass
        t.label = key
        nt.links.new(sock(mp.outputs, "Vector"), sock(t.inputs, "Vector"))
        return t
    maps = ent.get("maps", {})
    if "albedo" in maps:
        nt.links.new(sock(tex("albedo", False).outputs, "Color"), sock(b.inputs, "Base Color"))
    if "roughness" in maps:
        nt.links.new(sock(tex("roughness", True).outputs, "Color"), sock(b.inputs, "Roughness"))
    if "metallic" in maps:
        nt.links.new(sock(tex("metallic", True).outputs, "Color"), sock(b.inputs, "Metallic"))
    if "normal" in maps:
        nm = nt.nodes.new("ShaderNodeNormalMap")
        nt.links.new(sock(tex("normal", True).outputs, "Color"), sock(nm.inputs, "Color"))
        nt.links.new(sock(nm.outputs, "Normal"), sock(b.inputs, "Normal"))
    elif "height" in maps:
        bp = nt.nodes.new("ShaderNodeBump")
        sock(bp.inputs, "Distance").default_value = 0.002
        nt.links.new(sock(tex("height", True).outputs, "Color"), sock(bp.inputs, "Height"))
        nt.links.new(sock(bp.outputs, "Normal"), sock(b.inputs, "Normal"))
    return m


def assign(ob, mat):
    ob.data.materials.clear()
    ob.data.materials.append(mat)


def build_materials(kit, kit_dir, cols, placed):
    grey = grey_material()
    mk = {}                                   # material label / asset id (lower case) → material
    for c in ("Architecture", "Openings", "Objects", "Fixtures", "Placeholders"):
        for ob in cols[c].objects:
            if ob.type == "MESH" and ob.get("source") != "object-capture":   # detailed models keep their texture
                assign(ob, grey)
    for ent in kit.get("materials", []):
        mat = fitted_material(ent, kit_dir)
        tgt = (ent.get("applies_to") or "").strip()
        obs = []
        if tgt == "floor":
            obs = [o for o in cols["Architecture"].objects if o.get("strata_kind") == "floor"]
        elif tgt == "wall":
            obs = [o for o in cols["Architecture"].objects if o.get("strata_kind") == "wall"]
        elif tgt == "ceiling":
            obs = [o for o in cols["Architecture"].objects if o.get("strata_kind") == "ceiling"]
        elif tgt.startswith("object:"):
            ob = placed.get(tgt.split(":", 1)[1])
            obs = [ob] if ob else []
        for ob in obs:
            assign(ob, mat)
        log("material %s → %s (%d objects)" % (mat.name, tgt or "unassigned", len(obs)))
        for key in (ent.get("label"), ent.get("asset")):
            if key:
                mk[key.lower()] = mat
    # per-part materials from parts.json ("material": label or material asset id)
    for ob in cols["Objects"].objects:
        if ob.type != "MESH" or "strata_parts" not in ob:
            continue
        parts = json.loads(ob["strata_parts"])
        want = [mk.get((p.get("material") or "").lower()) for p in parts]
        if not any(want):
            continue
        if not ob.data.materials:
            ob.data.materials.append(grey)
        slot = {}
        for m in want:
            if m is not None and m.name not in slot:
                ob.data.materials.append(m)
                slot[m.name] = len(ob.data.materials) - 1
        lay = ob.data.attributes.get(PART_LAYER)
        for poly in ob.data.polygons:
            k = lay.data[poly.index].value if lay is not None else 0
            if k < len(want) and want[k] is not None:
                poly.material_index = slot[want[k].name]
        log("parts materials on %s: %s" % (ob.name, [p.get("material") for p in parts]))


# ---------------------------------------------------------------- cameras

def build_cameras(kit, kit_dir, cols):
    cams = []
    for i, p in enumerate(kit.get("photos", [])):
        if not p.get("in_project_frame"):
            continue
        fx, fy, cx, cy = p["K"]
        w, h = p["w"], p["h"]
        name = "%s/%s" % (p["asset"], Path(p["file"]).name)
        cd = bpy.data.cameras.new(name)
        cd.sensor_fit = "AUTO"              # sensor_width spans the larger image side
        cd.sensor_width = 36.0
        cd.lens = fx * cd.sensor_width / max(w, h)
        cd.shift_x = (w / 2.0 - cx) / max(w, h)
        cd.shift_y = (cy - h / 2.0) / max(w, h)
        cd.clip_start, cd.clip_end = 0.02, 100.0
        img = kit_dir / p["file"]
        if img.exists():
            try:
                bg = cd.background_images.new()
                bg.image = bpy.data.images.load(str(img), check_existing=True)
                cd.show_background_images = True
            except Exception as ex:
                log("background image failed:", ex)
        ob = bpy.data.objects.new(name, cd)
        cols["Cameras"].objects.link(ob)
        ob.matrix_world = A @ m4(p["c2w"])
        ob["w"], ob["h"], ob["K"], ob["file"], ob["strata_asset"] = w, h, list(p["K"]), p["file"], p["asset"]
        ob["pixel_aspect_fy_over_fx"] = fy / fx
        cams.append(ob)
    return cams


def use_camera(scene, cam):
    scene.camera = cam
    scene.render.resolution_x, scene.render.resolution_y = int(cam["w"]), int(cam["h"])
    scene.render.pixel_aspect_x = scene.render.pixel_aspect_y = 1.0


# ---------------------------------------------------------------- render check

def pick_engine(scene):
    for e in ("BLENDER_EEVEE_NEXT", "BLENDER_EEVEE", "BLENDER_WORKBENCH", "CYCLES"):
        try:
            scene.render.engine = e
            return e
        except TypeError:
            continue
    return scene.render.engine


def render_check(scene, cams, blend_path):
    if not cams:
        log("render check: no cameras")
        return []
    pref = [c for c in cams if c.get("strata_asset", "").startswith("photos")] or cams
    step = max(1, len(pref) // 3)
    chosen = pref[::step][:3]
    eng = pick_engine(scene)
    if eng == "CYCLES":
        scene.cycles.samples = 8
    try:
        fmt = [i.identifier for i in bpy.types.ImageFormatSettings.bl_rna.properties["file_format"].enum_items]
        scene.render.image_settings.file_format = "PNG" if "PNG" in fmt else fmt[0]
    except Exception:
        pass
    outs = []
    for i, c in enumerate(chosen):
        use_camera(scene, c)
        scene.render.resolution_percentage = max(1, min(100, int(100 * 320 / max(c["w"], c["h"]))))
        out = blend_path.with_name("%s_check_%d.png" % (blend_path.stem, i))
        scene.render.filepath = str(out)
        try:
            bpy.ops.render.render(write_still=True)
            outs.append(str(out))
        except Exception as ex:
            log("render failed (%s): %s" % (eng, ex))
    scene.render.resolution_percentage = 100
    if cams:
        use_camera(scene, cams[0])
    log("render check (%s):" % eng, outs)
    return outs


# ---------------------------------------------------------------- main

def build(kit_dir, out_blend, render=False):
    kit_dir, out_blend = Path(kit_dir), Path(out_blend).resolve()
    if (kit_dir / "kit" / "kit.json").exists():
        kit_dir = kit_dir / "kit"
    kit = json.loads((kit_dir / "kit.json").read_text())
    scene = bpy.context.scene
    cols = reset_scene()
    scene.unit_settings.system = "METRIC"
    scene.unit_settings.scale_length = 1.0
    walls, top, bottoms = build_walls(kit, cols)
    build_openings(kit, cols, walls)
    build_floor_ceiling(kit, cols, top, bottoms)
    placed = build_objects(kit, kit_dir, cols)
    build_fixtures(kit, cols)
    build_materials(kit, kit_dir, cols, placed)
    cams = build_cameras(kit, kit_dir, cols)
    # neutral lighting so render checks are readable (not part of the reconstruction)
    if scene.world is None:
        scene.world = bpy.data.worlds.new("World")
    scene.world.use_nodes = True
    bgn = next((n for n in scene.world.node_tree.nodes if n.type == "BACKGROUND"), None)
    if bgn is not None:
        sock(bgn.inputs, "Color").default_value = (0.8, 0.8, 0.8, 1)
        sock(bgn.inputs, "Strength").default_value = 1.0
    if top is not None:
        ld = bpy.data.lights.new("Room light", "POINT")
        ld.energy = 300
        c = sum((w.matrix_world.translation for w in walls), Vector()) / max(1, len(walls))
        lo = bpy.data.objects.new("Room light", ld)
        scene.collection.objects.link(lo)
        lo.location = (c.x, c.y, top - 0.3)
    if cams:
        use_camera(scene, cams[0])
    scene["strata_kit"] = str(kit_dir)
    scene["strata_project"] = kit.get("project", {}).get("name") or ""
    out_blend.parent.mkdir(parents=True, exist_ok=True)
    bpy.ops.wm.save_as_mainfile(filepath=str(out_blend))
    log("saved", out_blend, "walls=%d objects=%d cameras=%d" % (len(walls), len(placed), len(cams)))
    if render:
        render_check(scene, cams, out_blend)


def main():
    argv = sys.argv[sys.argv.index("--") + 1:] if "--" in sys.argv else []
    flags = [a for a in argv if a.startswith("--")]
    pos = [a for a in argv if not a.startswith("--")]
    if len(pos) != 2:
        raise SystemExit("usage: blender -b --factory-startup --python blender_build.py -- KIT_DIR OUT.blend [--render-check]")
    build(pos[0], pos[1], render="--render-check" in flags)


if __name__ == "__main__":
    main()
