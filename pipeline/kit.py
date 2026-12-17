#!/usr/bin/env python3
"""Room kit: turn a Strata project into a clean-rebuild kit for an agent + Blender.

    python kit.py PROJECT_DIR_OR_ZIP -o OUT [--ingest-out DIR]

Writes OUT/kit/:

  kit.json                 everything below, units "m", ARKit world (+Y up)
  refs/<asset>/...         reference photos (posed stills) of every asset
  objects/<asset>/         per scanned object: box.json, photos/, photos.json,
                           scan_mm.stl + scan_mm.ply (cropped scene mesh, object frame, mm),
                           README.txt (what an agent should do), and later model.* from the agent
  materials/<asset>/       fitted PBR maps (copied from INGEST_OUT/<asset>/material/) when present

Object frame of scan_mm.* / model.* ("object CAD frame", right-handed, Z up, millimetres):
  origin = centre of the box BASE (box.center − h/2 on the up axis)
  +X = box local x (the width axis)        ARKit: ( cos yaw, 0, −sin yaw)
  +Y = −(box local z) (the depth axis)     ARKit: (−sin yaw, 0, −cos yaw)
  +Z = up                                  ARKit: (0, 1, 0)
This is exactly the Blender object frame of an object at location = base centre,
rotation_euler.z = yaw (ARKit (x, y, z) → Blender (x, −z, y)), so a model in this frame drops in with
matrix_world = T(base) · Rz(yaw) · S(0.001).

Never deletes anything an agent put into objects/<asset>/ (model.*).
"""
import argparse, json, math, os, shutil, struct, sys, tempfile, zipfile
from pathlib import Path
import numpy as np

KINDS_WITH_PHOTOS = ("room", "object", "fixture", "photos")
CROP_MARGIN = 0.03         # m, box expansion for the mesh crop
SUPPORT_TOL = 0.015        # m, triangles this close to supportY ...
SUPPORT_NY = 0.9           # ... and this horizontal (|n_y|) are the support plane
MAP_NAMES = ("albedo", "normal", "roughness", "height", "metallic", "ao")


# ---------------------------------------------------------------- small helpers

def jload(p):
    with open(p, "r", encoding="utf-8") as f:
        return json.load(f)


def jdump(obj, p):
    Path(p).parent.mkdir(parents=True, exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        json.dump(obj, f, indent=1)


def read_jsonl(p):
    out = []
    try:
        with open(p, "r", encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if not line:
                    continue
                try:
                    out.append(json.loads(line))
                except json.JSONDecodeError:
                    pass          # truncated last line after a crash
    except FileNotFoundError:
        pass
    return out


def mat4(rowmajor16):
    return np.asarray(rowmajor16, float).reshape(4, 4)


def wrap_yaw(y):
    """Wrap to (−π/2, π/2] (an upright box is symmetric under 180°)."""
    y = math.fmod(y, math.pi)
    if y <= -math.pi / 2:
        y += math.pi
    elif y > math.pi / 2:
        y -= math.pi
    return y


def box_axes(yaw):
    """ARKit unit vectors of the box local x, y, z (FORMAT.md 'Upright boxes')."""
    c, s = math.cos(yaw), math.sin(yaw)
    return np.array([c, 0, -s]), np.array([0.0, 1, 0]), np.array([s, 0, c])


def world_to_cad(box):
    """4x4 mapping ARKit world metres → object CAD frame (Z up) metres."""
    ex, ey, ez = box_axes(box["yaw"])
    base = np.asarray(box["center"], float) - ey * box["size"][1] / 2
    R = np.stack([ex, -ez, ey])           # rows: CAD X, Y, Z in ARKit coordinates
    M = np.eye(4)
    M[:3, :3] = R
    M[:3, 3] = -R @ base
    return M


def link_or_copy(src, dst):
    dst = Path(dst)
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists():
        dst.unlink()
    try:
        os.link(src, dst)
    except OSError:
        shutil.copy2(src, dst)


# ---------------------------------------------------------------- mesh I/O

def read_ply(path):
    """Binary little-endian PLY as written by MeshExporter (float xyz; uchar-count int faces).
    Tolerates extra vertex properties and non-triangle faces only in the generic slow path."""
    with open(path, "rb") as f:
        data = f.read()
    end = data.find(b"end_header")
    if end < 0:
        raise ValueError("not a PLY")
    nl = data.find(b"\n", end)
    header = data[:nl].decode("ascii", "replace").splitlines()
    body = data[nl + 1:]
    if not any(l.startswith("format binary_little_endian") for l in header):
        raise ValueError("only binary_little_endian PLY is supported")
    elems, cur = [], None
    for l in header:
        t = l.split()
        if not t:
            continue
        if t[0] == "element":
            cur = {"name": t[1], "n": int(t[2]), "props": []}
            elems.append(cur)
        elif t[0] == "property" and cur is not None:
            cur["props"].append(t[1:])
    tmap = {"float": "<f4", "float32": "<f4", "double": "<f8", "float64": "<f8", "uchar": "u1",
            "uint8": "u1", "char": "i1", "int8": "i1", "ushort": "<u2", "uint16": "<u2", "short": "<i2",
            "int16": "<i2", "int": "<i4", "int32": "<i4", "uint": "<u4", "uint32": "<u4"}
    off, V, F = 0, None, None
    for e in elems:
        if e["name"] == "vertex":
            dt = np.dtype([(p[-1], tmap[p[0]]) for p in e["props"]])
            arr = np.frombuffer(body, dt, e["n"], off)
            off += dt.itemsize * e["n"]
            V = np.stack([arr["x"], arr["y"], arr["z"]], 1).astype(np.float64)
        elif e["name"] == "face":
            p = e["props"][0]
            if len(e["props"]) == 1 and p[0] == "list" and tmap[p[1]] == "u1" and tmap[p[2]] in ("<i4", "<u4"):
                dt = np.dtype([("n", "u1"), ("i", tmap[p[2]], 3)])
                arr = np.frombuffer(body, dt, e["n"], off)
                if e["n"] and not np.all(arr["n"] == 3):
                    raise ValueError("non-triangle faces")
                off += dt.itemsize * e["n"]
                F = arr["i"].astype(np.int64)
            else:
                raise ValueError("unsupported face layout: %r" % e["props"])
        else:
            raise ValueError("unsupported PLY element %s" % e["name"])
    if V is None:
        raise ValueError("PLY has no vertices")
    return V, (F if F is not None else np.zeros((0, 3), np.int64))


def write_stl(path, V, F):
    tri = V[F].astype(np.float32)
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    ln = np.linalg.norm(n, axis=1, keepdims=True)
    n = np.where(ln > 0, n / np.maximum(ln, 1e-30), 0).astype(np.float32)
    rec = np.zeros(len(F), np.dtype([("n", "<f4", 3), ("v", "<f4", (3, 3)), ("a", "<u2")]))
    rec["n"], rec["v"] = n, tri
    with open(path, "wb") as f:
        f.write(b"Strata room kit scan, object CAD frame (Z up), millimetres".ljust(80, b" "))
        f.write(struct.pack("<I", len(F)))
        f.write(rec.tobytes())


def write_ply(path, V, F, comment):
    hdr = ("ply\nformat binary_little_endian 1.0\ncomment %s\nelement vertex %d\n"
           "property float x\nproperty float y\nproperty float z\nelement face %d\n"
           "property list uchar int vertex_indices\nend_header\n" % (comment, len(V), len(F)))
    fr = np.zeros(len(F), np.dtype([("n", "u1"), ("i", "<i4", 3)]))
    fr["n"], fr["i"] = 3, F
    with open(path, "wb") as f:
        f.write(hdr.encode("ascii"))
        f.write(V.astype("<f4").tobytes())
        f.write(fr.tobytes())


def crop_object_mesh(V, F, box):
    """Triangles of the scene mesh inside the box (+margin), minus the support plane.
    Returns (V_mm, F) in the object CAD frame, plus stats."""
    M = world_to_cad(box)
    L = V @ M[:3, :3].T + M[:3, 3]                       # CAD frame, metres
    w, h, d = box["size"]
    lo = np.array([-w / 2, -d / 2, 0.0]) - CROP_MARGIN
    hi = np.array([w / 2, d / 2, h]) + CROP_MARGIN
    inside = np.all((L >= lo) & (L <= hi), axis=1)
    keep = inside[F].all(axis=1)
    support_y = box.get("supportY")
    if support_y is None:
        support_y = box["center"][1] - h / 2
    tri = V[F]
    n = np.cross(tri[:, 1] - tri[:, 0], tri[:, 2] - tri[:, 0])
    ln = np.linalg.norm(n, axis=1)
    ny = np.abs(n[:, 1]) / np.maximum(ln, 1e-12)
    on_support = (np.abs(tri[:, :, 1] - support_y) < SUPPORT_TOL).all(axis=1) & (ny > SUPPORT_NY)
    dropped_support = int((keep & on_support).sum())
    keep &= ~on_support
    Fk = F[keep]
    used = np.unique(Fk)
    remap = np.full(len(V), -1, np.int64)
    remap[used] = np.arange(len(used))
    return L[used] * 1000.0, remap[Fk], {"triangles_in": int(len(F)), "triangles_kept": int(len(Fk)),
                                         "support_dropped": dropped_support}


# ---------------------------------------------------------------- project reading

def find_project_root(src, workdir):
    src = Path(src)
    if src.is_file() and zipfile.is_zipfile(src):
        dest = Path(workdir) / "_extract"
        if dest.exists():
            shutil.rmtree(dest)
        with zipfile.ZipFile(src) as z:
            for m in z.infolist():               # refuse path traversal
                p = (dest / m.filename).resolve()
                if not str(p).startswith(str(dest.resolve())):
                    raise ValueError("unsafe path in zip: %s" % m.filename)
            z.extractall(dest)
        src = dest
    if (src / "project.json").exists() or (src / "assets").is_dir():
        return src
    hits = sorted(src.rglob("project.json"), key=lambda p: len(p.parts))
    if hits:
        return hits[0].parent
    raise FileNotFoundError("no project.json / assets/ under %s" % src)


def load_assets(root, warnings):
    pj = {}
    if (root / "project.json").exists():
        pj = jload(root / "project.json")
    listed = {a.get("id"): a for a in pj.get("assets", []) if a.get("id")}
    assets = []
    adir = root / "assets"
    ids = sorted(p.name for p in adir.iterdir() if p.is_dir()) if adir.is_dir() else []
    for aid in ids:
        d = adir / aid
        cap = {}
        if (d / "capture.json").exists():
            try:
                cap = jload(d / "capture.json")
            except Exception as ex:
                warnings.append("%s: unreadable capture.json (%s)" % (aid, ex))
        pb = cap.get("project") or {}
        li = listed.get(aid, {})
        kind = pb.get("kind") or li.get("kind")
        if not kind:
            warnings.append("%s: unknown asset kind, skipped" % aid)
            continue
        reloc = pb.get("relocalized", li.get("relocalized"))
        if aid == (pj.get("anchor") or pb.get("anchor")):
            reloc = True              # the anchor's own world map defines the project frame
        assets.append({"id": aid, "dir": d, "kind": kind, "name": pb.get("name") or li.get("name") or cap.get("name") or aid,
                       "relocalized": bool(reloc) if reloc is not None else False,
                       "s2p": pb.get("session_to_project"), "capture": cap})
    if not pj.get("anchor"):
        anchors = [a["capture"].get("project", {}).get("anchor") for a in assets]
        anchors = [x for x in anchors if x]
        if anchors:
            pj["anchor"] = max(set(anchors), key=anchors.count)
            for a in assets:
                if a["id"] == pj["anchor"]:
                    a["relocalized"] = True
    for aid in listed:
        if aid not in ids:
            warnings.append("%s: listed in project.json but folder missing" % aid)
    return pj, assets


def asset_ok_frame(a):
    """True when the asset's poses/positions are in the project frame."""
    return a["relocalized"]


# ---------------------------------------------------------------- RoomPlan elements

def element_record(e):
    T = mat4(e["transform"])
    poly = [list(map(float, p)) for p in (e.get("polygon") or [])]
    poly_world = [list((T @ np.r_[np.asarray(p, float)[:3], 1.0])[:3]) for p in poly]
    return {"id": e.get("id"), "kind": e.get("kind"), "category": e.get("category", e.get("kind")),
            "attributes": e.get("attributes") or {}, "parent": e.get("parent"),
            "transform": [float(x) for x in e["transform"]], "dimensions": [float(x) for x in e.get("dimensions", [0, 0, 0])],
            "center": T[:3, 3].tolist(), "polygon": poly, "polygon_world": poly_world,
            "confidence": e.get("confidence")}


def element_to_box(e):
    """RoomPlan object element → upright box (FORMAT.md convention)."""
    T = mat4(e["transform"])
    x = T[:3, 0]
    yaw = math.atan2(-x[2], x[0])               # local x = (cos yaw, 0, −sin yaw)
    w, h, d = [float(v) for v in e.get("dimensions", [0, 0, 0])]
    if w < d:
        w, d = d, w
        yaw += math.pi / 2
    return {"center": T[:3, 3].tolist(), "size": [w, h, d], "yaw": wrap_yaw(yaw)}


def box_contains_xz(box, p, margin=0.10):
    ex, _, ez = box_axes(box["yaw"])
    q = np.asarray(p, float) - np.asarray(box["center"], float)
    return abs(q @ ex) <= box["size"][0] / 2 + margin and abs(q @ ez) <= box["size"][2] / 2 + margin


# ---------------------------------------------------------------- photos

def collect_photos(a, kit, rel_kit, warnings, dest_rel=None):
    """Posed stills of an asset → list of reference photo records; images linked into the kit."""
    d = a["dir"]
    recs = read_jsonl(d / "stills" / "stills.jsonl")
    out = []
    dest_rel = dest_rel or ("refs/%s" % a["id"])
    for r in recs:
        f = r.get("file")
        if not f or "pose" not in r or "K" not in r:
            continue
        src = d / "stills" / f
        if not src.exists():
            warnings.append("%s: still %s missing" % (a["id"], f))
            continue
        link_or_copy(src, kit / dest_rel / f)
        out.append({"asset": a["id"], "kind": a["kind"], "index": r.get("i"), "file": "%s/%s" % (dest_rel, f),
                    "c2w": [float(x) for x in r["pose"]], "K": [float(x) for x in r["K"]],
                    "w": int(r["w"]), "h": int(r["h"]), "track": r.get("track"),
                    "in_project_frame": asset_ok_frame(a)})
    return out


# ---------------------------------------------------------------- materials

def phone_look(a, mj):
    """The phone preview's choices (ondevice/material/look.json, app build 129+): tile size, turn,
    texture source, shine/bumps. Returns {} when absent. scale = chosen tile / measured sample size."""
    d = a["dir"] / "ondevice" / "material"
    if not (d / "look.json").exists():
        return {}
    try:
        lk = jload(d / "look.json")
    except Exception:
        return {}
    sample = None
    if (d / "preview.json").exists():
        try:
            sample = float(jload(d / "preview.json").get("size_m") or 0) or None
        except Exception:
            sample = None
    if sample is None and (mj.get("plane") or {}).get("size"):
        sample = float(mj["plane"]["size"][0])
    tile_m = float(lk.get("tileCm", 0)) / 100 if lk.get("tileCm") else None
    scale = tile_m / sample if tile_m and sample else 1.0
    if abs(scale - 1) < 0.02:
        scale = 1.0
    return {"rotation_deg": float(lk.get("rotation", 0.0)), "scale": scale, "tile_m": tile_m, "sample_m": sample,
            "source": lk.get("source", "blend"), "shine": bool(lk.get("shine", True)), "bumps": bool(lk.get("bumps", True))}


def material_entry(a, kit, ingest_out, warnings):
    mj = {}
    if (a["dir"] / "material.json").exists():
        mj = jload(a["dir"] / "material.json")
    else:
        warnings.append("%s: material asset without material.json" % a["id"])
    ent = {"asset": a["id"], "name": a["name"], "label": mj.get("label") or a["name"],
           "applies_to": mj.get("applies_to") or "", "plane": mj.get("plane"), "repeat_m": mj.get("repeat_m"),
           "fitted": False, "maps": {}, "size_m": None, "raw": "assets/%s" % a["id"]}
    look = phone_look(a, mj)
    if look:
        ent["look"] = look
    fit = Path(ingest_out) / a["id"] / "material" if ingest_out else None
    if fit and fit.is_dir():
        dest = kit / "materials" / a["id"]
        for nm in MAP_NAMES:
            for ext in (".png", ".jpg", ".exr", ".tif"):
                p = fit / (nm + ext)
                if p.exists():
                    link_or_copy(p, dest / p.name)
                    ent["maps"][nm] = "materials/%s/%s" % (a["id"], p.name)
                    break
        mo = {}
        if (fit / "material_out.json").exists():
            mo = jload(fit / "material_out.json")
            shutil.copy2(fit / "material_out.json", dest / "material_out.json")
        sz = mo.get("size_m")
        if isinstance(sz, (int, float)):
            sz = [float(sz), float(sz)]
        if sz is None and mj.get("repeat_m"):
            sz = mj["repeat_m"]
        if sz is None and mj.get("plane", {}).get("size"):
            sz = mj["plane"]["size"]
        ent["size_m"] = [float(v) for v in sz] if sz else None
        ent["fitted"] = bool(ent["maps"])
        ent["fit_info"] = {k: v for k, v in mo.items() if k != "size_m" and isinstance(v, (int, float, str, bool))}
        if not ent["maps"]:
            warnings.append("%s: fitted folder has no maps" % a["id"])
    else:
        phone = a["dir"] / "ondevice" / "material"
        if (phone / "albedo.png").exists():
            # the phone's quick preview fit: better than nothing until material.py has run
            dest = kit / "materials" / a["id"]
            sharp = look.get("source") == "sharp"
            for nm in ("albedo", "roughness", "normal"):
                if (nm == "roughness" and not look.get("shine", True)) or (nm == "normal" and not look.get("bumps", True)):
                    continue
                p = phone / (nm + ".png")
                if sharp and nm in ("albedo", "normal") and (phone / (nm + "_sharp.png")).exists():
                    p = phone / (nm + "_sharp.png")
                if p.exists():
                    link_or_copy(p, dest / p.name)
                    ent["maps"][nm] = "materials/%s/%s" % (a["id"], p.name)
            sz = (mj.get("plane") or {}).get("size")
            if look.get("source"):
                ent["fit_info"] = {"phone_texture": look["source"]}
            ent["size_m"] = [float(v) for v in sz] if sz else None
            ent["fitted"] = True
            ent["fit_info"] = dict(ent.get("fit_info") or {}, source="phone preview (ondevice/material)")
            warnings.append("%s: using the phone's preview maps; run ingest for the full fit" % a["id"])
        else:
            warnings.append("%s: material not fitted yet (%s); using raw sample" % (
                a["id"], "no %s" % fit if fit else "no --ingest-out"))
    phone_maps = "phone preview" in str((ent.get("fit_info") or {}).get("source", ""))
    if look and phone_maps and ent.get("size_m") and look["scale"] != 1.0:
        # the user set a different real tile size on the phone than the sample measured: trust them for the
        # phone's own maps. A PC fit (material.py) measures its own size_m, so it is left as measured.
        ent["size_m_measured"] = ent["size_m"]
        ent["size_m"] = [v * look["scale"] for v in ent["size_m"]]
        warnings.append("%s: tile size scaled x%.2f from the phone preview setting (%.0f cm)"
                        % (a["id"], look["scale"], (look.get("tile_m") or 0) * 100))
    return ent


# ---------------------------------------------------------------- objects

OBJECT_README = """Object "{name}" ({category}), asset {id}

Files
  box.json        fitted upright box in the ARKit world (metres, +Y up) and the transform of this folder's frame
  scan_mm.stl     cropped LiDAR scene mesh of the object, OBJECT CAD FRAME, MILLIMETRES (also scan_mm.ply)
  photos/         posed close-up photos of the object (photos.json: c2w row-major ARKit camera, K, w, h)

Object CAD frame (right-handed, Z up, mm)
  origin = centre of the box base (the floor/support contact), +Z up,
  +X = box width axis, +Y = minus the box depth axis.  Box extents: X ±{wx:.0f}, Y ±{dy:.0f}, Z 0..{hz:.0f} mm.

Task for an agent
  Follow the repo skill "rebuild-object" (.claude/skills/rebuild-object/SKILL.md). In short:
  reverse-engineer scan_mm.stl in ScanRuler (MCP server "scanruler") into a clean parametric model
  (the scan is iPhone LiDAR, ~1 cm noise: it gives overall size and layout, not boards or reveals;
  read photos/ for those). Model each board / panel / door / drawer front as its OWN body with real
  nominal thickness and the deliberate gaps between them. Export model.3mf (one object per body,
  named) — or model.stl/obj/glb/ply for a single piece — IN THE SAME FRAME AND UNITS (object CAD
  frame, millimetres) into this folder, plus optional parts.json:
    {{"<body name>": {{"material": "<material label>", "grain": "x|y|z"}}}}
  (grain defaults to each body's longest axis).
  The Blender builder (blender_build.py) picks up model.* automatically and places it in the room;
  without it the object stays a box placeholder. Do not move or rotate the model to "fix" placement:
  placement comes from box.json.
{flag}"""


def build_object(a, kit, warnings, photos_out):
    d = a["dir"]
    od = kit / "objects" / a["id"]
    od.mkdir(parents=True, exist_ok=True)
    oj = jload(d / "object.json") if (d / "object.json").exists() else {}
    box = oj.get("box")
    ent = {"asset": a["id"], "name": a["name"], "category": oj.get("category") or "object",
           "box": box, "seed": oj.get("seed"), "relocalized": a["relocalized"],
           "place": bool(box) and a["relocalized"], "dir": "objects/%s" % a["id"],
           "scan_stl": None, "scan_ply": None, "photos": "objects/%s/photos.json" % a["id"]}
    if not a["relocalized"]:
        warnings.append("%s: object not relocalized into the project frame; not placed" % a["id"])
    mesh_path = d / "mesh" / "mesh.ply"
    cluster = None
    if not box and oj.get("seed") and mesh_path.exists():
        # the phone only saved where it was aimed: cut the object out of the scene mesh around that point
        try:
            import objects as objx
            V, F = read_ply(mesh_path)
            box, idx, st = objx.extract(V, F, oj["seed"])
            cluster = objx.surface_points(V, F)[idx]
            ent["box"] = box
            ent["fit_source"] = "pc-extracted"
            ent["extract_stats"] = st
            ent["place"] = a["relocalized"]
        except Exception as ex:
            warnings.append("%s: couldn't cut the object out of the scan around the seed: %s" % (a["id"], ex))
    if box and mesh_path.exists() and (d / "object" / "model_oc.usdz").exists():
        # a detailed (Object Capture) model and a scan of the same object: put the model where the scan is
        link_or_copy(d / "object" / "model_oc.usdz", od / "reference_oc.usdz")
        box = place_detailed(a, d, od, box, cluster, ent, warnings) or box
    if not box:
        if oj.get("extract") == "object-capture":
            warnings.append("%s: Object Capture only (detailed model in its own frame%s); not placed in the room"
                            % (a["id"], "" if (d / "object" / "model_oc.usdz").exists()
                               else ", model not built yet: run Build detailed model on the phone"))
        elif oj.get("extract") == "later":
            warnings.append("%s: scan-only object (seed %s): not placed until it is extracted from the scan"
                            % (a["id"], "set" if oj.get("seed") else "missing"))
        else:
            warnings.append("%s: object.json has no fitted box" % a["id"])
    else:
        box = dict(box)
        box["yaw"] = float(box.get("yaw", 0.0))
        ent["box"] = box
        M = world_to_cad(box)
        jdump({"box": box, "units": "m", "world": "arkit (+Y up)",
               "cad_frame": "origin box base centre, +X box local x, +Y = -box local z, +Z up; scan/model in mm",
               "world_to_cad_m": M.reshape(-1).tolist(),
               "cad_to_world_m": np.linalg.inv(M).reshape(-1).tolist(),
               "category": ent["category"], "name": a["name"], "relocalized": a["relocalized"]}, od / "box.json")
        mesh = d / "mesh" / "mesh.ply"
        if mesh.exists():
            try:
                V, F = read_ply(mesh)
                Vmm, Fc, st = crop_object_mesh(V, F, box)
                if len(Fc):
                    write_stl(od / "scan_mm.stl", Vmm, Fc)
                    write_ply(od / "scan_mm.ply", Vmm, Fc, "Strata room kit scan, object CAD frame (Z up), millimetres")
                    ent["scan_stl"] = "objects/%s/scan_mm.stl" % a["id"]
                    ent["scan_ply"] = "objects/%s/scan_mm.ply" % a["id"]
                else:
                    warnings.append("%s: mesh crop is empty" % a["id"])
                ent["scan_stats"] = st
            except Exception as ex:
                warnings.append("%s: mesh unreadable (%s)" % (a["id"], ex))
        elif (d / "object" / "scan_mm.stl").exists():
            # no scene mesh exported, but the phone cut the object's own mesh (same frame and rules)
            for nm in ("scan_mm.stl", "scan_mm.ply"):
                if (d / "object" / nm).exists():
                    link_or_copy(d / "object" / nm, od / nm)
            ent["scan_stl"] = "objects/%s/scan_mm.stl" % a["id"]
            if (od / "scan_mm.ply").exists():
                ent["scan_ply"] = "objects/%s/scan_mm.ply" % a["id"]
            ent["scan_stats"] = {"source": "phone (object/scan_mm.*)"}
        else:
            warnings.append("%s: no mesh/mesh.ply" % a["id"])
    if (d / "object" / "model_oc.usdz").exists():
        # Object Capture model from the phone: a textured reference in its own frame
        link_or_copy(d / "object" / "model_oc.usdz", od / "reference_oc.usdz")
        ent["reference_model"] = "objects/%s/reference_oc.usdz" % a["id"]
    ph = collect_photos(a, kit, None, warnings, dest_rel="objects/%s/photos" % a["id"])
    jdump(ph, od / "photos.json")
    photos_out.extend(ph)
    s = (box or {}).get("size") or [0, 0, 0]
    flag = ("\nWARNING: this asset was NOT relocalized into the project frame; its box and photos are in their own\n"
            "session frame. The builder does not place it until it is registered.\n" if not a["relocalized"] else "")
    with open(od / "README.txt", "w", encoding="utf-8") as f:
        f.write(OBJECT_README.format(name=a["name"], category=ent["category"], id=a["id"],
                                     wx=s[0] * 500, dy=s[2] * 500, hz=s[1] * 1000, flag=flag))
    for ext in ("stl", "obj", "glb", "gltf", "ply"):
        if (od / ("model." + ext)).exists():
            ent["model"] = "objects/%s/model.%s" % (a["id"], ext)
            break
    return ent


def place_detailed(a, d, od, box, cluster, ent, warnings):
    """Registers the Object Capture model onto the scanned object (yaw + translation; both are metric and
    gravity-up) and writes it into the object CAD frame as detail.obj (+ .mtl, textures; millimetres).
    blender_build imports it textured when no hand-made model.* exists. Returns the refined box or None."""
    try:
        import objects as objx
        V, F = read_ply(d / "mesh" / "mesh.ply")
        if cluster is None:
            # points of the scene mesh inside the phone's box
            P = objx.surface_points(V, F)
            M = world_to_cad(box)
            L = P @ M[:3, :3].T + M[:3, 3]
            w, h, dd = box["size"]
            inside = (np.abs(L[:, 0]) <= w / 2 + 0.03) & (np.abs(L[:, 1]) <= dd / 2 + 0.03) & (L[:, 2] > 0.03) & (L[:, 2] <= h + 0.03)
            cluster = P[inside]
        if len(cluster) < 50:
            warnings.append("%s: too little of the object in the scan to place the detailed model" % a["id"])
            return None
        tmp = od / "oc"
        obj = objx.usdz_to_obj(od / "reference_oc.usdz", tmp / "model_oc.obj")
        MV, MF = objx.read_obj(obj)
        support = box.get("supportY", box["center"][1] - box["size"][1] / 2)
        T, rs = objx.register(objx.surface_points(MV, MF), cluster, support)
        ent["detail_registration"] = rs
        if rs["inliers_3cm"] < 0.4:
            warnings.append("%s: detailed model didn't match the scan well (%.0f%% within 3 cm); not placed"
                            % (a["id"], rs["inliers_3cm"] * 100))
            return None
        placed = MV @ T[:3, :3].T + T[:3, 3]
        nb = objx.box_from_points(placed, support)
        Mc = world_to_cad(nb)
        S = np.diag([1000.0, 1000.0, 1000.0, 1.0]) @ Mc @ T          # model -> CAD frame, mm
        objx.write_obj_transformed(obj, od / "detail.obj", S)
        for f in tmp.iterdir():                                       # .mtl + textures beside detail.obj
            if f.suffix.lower() != ".obj":
                link_or_copy(f, od / f.name)
        ent["detail_model"] = "objects/%s/detail.obj" % a["id"]
        ent["box"] = nb
        ent["fit_source"] = (ent.get("fit_source") or "scene-mesh") + "+object-capture"
        return nb
    except Exception as ex:
        warnings.append("%s: couldn't place the detailed model: %s" % (a["id"], ex))
        return None


# ---------------------------------------------------------------- main

def build_kit(project_dir, out_dir, ingest_out=None):
    out_dir = Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    kit = out_dir / "kit"
    kit.mkdir(exist_ok=True)
    for sub in ("refs", "materials"):              # regenerated; objects/ is kept (agent models live there)
        if (kit / sub).exists():
            shutil.rmtree(kit / sub)
    warnings = []
    root = find_project_root(project_dir, out_dir)
    pj, assets = load_assets(root, warnings)
    if ingest_out is None and (out_dir / "ingest").is_dir():
        ingest_out = out_dir / "ingest"
    anchor = pj.get("anchor")
    byid = {a["id"]: a for a in assets}
    room = byid.get(anchor) if anchor in byid and byid[anchor]["kind"] == "room" else None
    if room is None or not (room["dir"] / "room" / "elements.json").exists():
        cands = [a for a in assets if a["kind"] == "room" and (a["dir"] / "room" / "elements.json").exists()]
        if cands:
            if room is not None:
                warnings.append("anchor %s has no room/elements.json; using %s" % (anchor, cands[0]["id"]))
            room = cands[0]
        elif room is None:
            warnings.append("no room asset with room/elements.json: no architecture in the kit")
    kj = {"format": "strata-room-kit", "version": 1, "units": "m", "world": "arkit (+Y up)",
          "blender_axes": "Blender (x, y, z) = ARKit (x, -z, y); upright box yaw → rotation_euler.z = yaw",
          "camera_axes": "c2w row-major, ARKit camera (+x right, +y up, looks down -z) = Blender camera convention",
          "object_frame": "scan_mm/model files: origin box base centre, +X box local x, +Y = -box local z, +Z up, millimetres",
          "project": {"id": pj.get("id") or root.name, "name": pj.get("name") or root.name, "created": pj.get("created")},
          "anchor": anchor, "room_asset": room["id"] if room else None,
          "walls": [], "doors": [], "windows": [], "openings": [], "floor": [], "roomplan_objects": [],
          "objects": [], "fixtures": [], "materials": [], "photos": [], "warnings": warnings}
    if room is not None and not room["relocalized"] and room["id"] != anchor:
        warnings.append("room asset %s is not the anchor and not relocalized" % room["id"])
    elements = []
    if room is not None:
        try:
            ej = jload(room["dir"] / "room" / "elements.json")
            elements = [element_record(e) for e in ej.get("elements", []) if e.get("transform")]
            kj["story"] = ej.get("story")
        except Exception as ex:
            warnings.append("room/elements.json unreadable (%s)" % ex)
    group = {"wall": "walls", "door": "doors", "window": "windows", "opening": "openings", "floor": "floor"}
    rp_objects = []
    for e in elements:
        if e["kind"] in group:
            kj[group[e["kind"]]].append(e)
        elif e["kind"] == "object":
            rp_objects.append(e)
    photos = []
    for a in assets:
        k = a["kind"]
        if k == "object":
            kj["objects"].append(build_object(a, kit, warnings, photos))
        elif k == "fixture":
            fj = jload(a["dir"] / "fixture.json") if (a["dir"] / "fixture.json").exists() else {}
            ph = collect_photos(a, kit, None, warnings)
            photos.extend(ph)
            if not fj.get("position"):
                warnings.append("%s: fixture without position" % a["id"])
            if not a["relocalized"]:
                warnings.append("%s: fixture not relocalized; not placed" % a["id"])
            kj["fixtures"].append({"asset": a["id"], "name": a["name"], "category": fj.get("category") or "fixture",
                                   "position": fj.get("position"), "normal": fj.get("normal"),
                                   "measure": fj.get("measure"), "relocalized": a["relocalized"],
                                   "place": bool(fj.get("position")) and a["relocalized"],
                                   "photos": [p["file"] for p in ph]})
        elif k in ("photos", "room"):
            photos.extend(collect_photos(a, kit, None, warnings))
        elif k == "material":
            kj["materials"].append(material_entry(a, kit, ingest_out, warnings))
        else:
            kj.setdefault("other_assets", []).append({"asset": a["id"], "kind": k, "name": a["name"],
                                                      "note": "unposed; not used by the kit"})
    for e in rp_objects:
        b = element_to_box(e)
        match = None
        for o in kj["objects"]:
            if o["box"] and o["relocalized"] and (box_contains_xz(b, o["box"]["center"]) or box_contains_xz(o["box"], b["center"])):
                match = o["asset"]
                break
        kj["roomplan_objects"].append({"id": e["id"], "category": e["category"], "box": b,
                                       "confidence": e["confidence"], "scanned_as": match})
    kj["unscanned_objects"] = [o for o in kj["roomplan_objects"] if not o["scanned_as"]]
    kj["photos"] = photos
    jdump(kj, kit / "kit.json")
    return kj


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("project", help="project folder (with project.json + assets/) or its .zip")
    ap.add_argument("-o", "--out", required=True, help="output folder; the kit goes to OUT/kit")
    ap.add_argument("--ingest-out", default=None,
                    help="folder with per-asset pipeline output (<asset>/material/...); default OUT/ingest if present")
    a = ap.parse_args(argv)
    kj = build_kit(a.project, a.out, a.ingest_out)
    print("kit: %d walls, %d doors, %d windows, %d objects (%d unscanned RoomPlan), %d fixtures, %d materials, %d photos"
          % (len(kj["walls"]), len(kj["doors"]), len(kj["windows"]), len(kj["objects"]), len(kj["unscanned_objects"]),
             len(kj["fixtures"]), len(kj["materials"]), len(kj["photos"])))
    for w in kj["warnings"]:
        print("warning:", w)
    print("wrote", Path(a.out) / "kit" / "kit.json")


if __name__ == "__main__":
    main()
