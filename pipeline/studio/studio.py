#!/usr/bin/env python3
"""Strata Studio: a local graphical front end for the Strata PC pipeline.

    python3 pipeline/studio/studio.py [--port 8765] [--workspace ~/StrataStudio] [--no-browser]

A stdlib HTTP server (127.0.0.1 only by default) serving a plain HTML/JS UI from static/:
pull captures and projects off the phone, keep them in a workspace, run ingest.py / kit.py /
material.py / blender_build.py as queued subprocesses with live logs, and look at the results
(Gaussian splats, meshes, images, pose correction, material maps) in the browser.

Workspace layout:
    settings.json        tool paths (Settings page)
    library/<item>/      imported projects and captures (a symlink for "link folder" imports)
    out/<item>/          pipeline output: ingest/<asset>/ (ingest + material), kit/, room.blend
    jobs/<id>.json|.log  job records and logs
    downloads/           partial phone downloads
"""
import argparse
import hashlib
import json
import mimetypes
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import traceback
import urllib.error
import urllib.parse
import urllib.request
import uuid
import webbrowser
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
PIPELINE = HERE.parent
STATIC = HERE / "static"
STAGES = ["extract", "select", "sfm", "fuse", "train", "export"]
VIEW_EXT = {".ply": "ply", ".sog": "splat", ".splat": "splat", ".glb": "mesh", ".gltf": "mesh", ".stl": "mesh",
            ".obj": "mesh", ".png": "image", ".jpg": "image", ".jpeg": "image", ".webp": "image"}
LIST_EXT = set(VIEW_EXT) | {".json", ".blend", ".usdz", ".log", ".txt", ".spz", ".npz"}
SKIP_DIRS = {"raw", "dataset", "sfm", "train", "__pycache__", "__MACOSX"}
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
TRAIN_PCT = re.compile(r"Training\s.*?\]\s*(\d{1,3})%")
SAFE_NAME = re.compile(r"[^A-Za-z0-9_.-]")


def now():
    return time.time()


def sanitize(name):
    s = SAFE_NAME.sub("_", name).strip("._") or "item"
    return s[:120]


# ----------------------------------------------------------------------------- settings

def default_settings():
    cands = [os.environ.get("STRATA_PYTHON"), str(PIPELINE.parent.parent / "work/venv/bin/python"),
             str(Path.home() / "Downloads/splat/work/venv/bin/python"), sys.executable]
    py = next((c for c in cands if c and Path(c).exists()), sys.executable)
    st_cands = [os.environ.get("SPLAT_TRANSFORM"), str(PIPELINE.parent.parent / "tools/node_modules/.bin/splat-transform"),
                shutil.which("splat-transform")]
    st = next((c for c in st_cands if c and Path(c).exists()), "splat-transform")
    cert = "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem"
    return {
        "python": py,
        "lichtfeld": os.environ.get("LICHTFELD", str(Path.home() / "gaussians/LichtFeld-Studio/build-linux-release/LichtFeld-Studio")),
        "splat_transform": st,
        "blender": shutil.which("blender") or "",
        "ssl_cert_file": os.environ.get("SSL_CERT_FILE") or (cert if Path(cert).exists() else ""),
        "phone_url": "",
    }


def tool_status(s):
    def exe(p):
        if not p:
            return False
        q = Path(p) if "/" in p else (Path(shutil.which(p)) if shutil.which(p) else None)
        return bool(q and q.exists() and os.access(q, os.X_OK))
    st = {"python": {"ok": exe(s["python"])}, "lichtfeld": {"ok": exe(s["lichtfeld"])},
          "splat_transform": {"ok": exe(s["splat_transform"])}, "blender": {"ok": exe(s["blender"])}}
    if not st["python"]["ok"]:
        st["python"]["why"] = f"Python not found at {s['python']}"
    if not st["lichtfeld"]["ok"]:
        st["lichtfeld"]["why"] = f"LichtFeld trainer not found at {s['lichtfeld']}: the train stage will fail (use 'Stop after' fuse)"
    if not st["splat_transform"]["ok"]:
        st["splat_transform"]["why"] = f"splat-transform not found at {s['splat_transform']}: the export stage will fail"
    if not st["blender"]["ok"]:
        st["blender"]["why"] = "Blender is not on PATH and no path is set in Settings" if not s["blender"] else f"Blender not found at {s['blender']}"
    return st


# ----------------------------------------------------------------------------- workspace

class PathError(Exception):
    pass


class Workspace:
    def __init__(self, root):
        self.root = Path(root).expanduser().absolute()
        for d in ("library", "out", "jobs", "downloads", "files", ".cache/thumbs"):
            (self.root / d).mkdir(parents=True, exist_ok=True)
        self.lib = self.root / "library"
        self.out = self.root / "out"
        self.jobs = self.root / "jobs"
        self.dl = self.root / "downloads"
        self.files = self.root / "files"          # links to loose splat/mesh files opened for viewing
        self.cache = self.root / ".cache"
        self.settings_file = self.root / "settings.json"
        self.lock = threading.Lock()
        s = default_settings()
        if self.settings_file.exists():
            try:
                s.update(json.loads(self.settings_file.read_text()))
            except Exception:
                pass
        self.settings = s

    def save_settings(self, upd):
        with self.lock:
            for k in default_settings():
                if k in upd and isinstance(upd[k], str):
                    self.settings[k] = upd[k].strip()
            self.settings_file.write_text(json.dumps(self.settings, indent=1))

    # Linked folders (imports by link) live outside the workspace; they are readable but never deleted.
    def allowed_roots(self):
        roots = [self.root.resolve()]
        for e in self.files.iterdir():
            if e.is_symlink():
                try:
                    roots.append(e.resolve())
                except OSError:
                    pass
        for e in self.lib.iterdir():
            if e.is_symlink():
                try:
                    roots.append(e.resolve())
                except OSError:
                    pass
        return roots

    def safe(self, rel):
        """Workspace-relative path from a URL -> resolved Path, inside the workspace (or a linked folder)."""
        if not isinstance(rel, str) or "\x00" in rel:
            raise PathError("bad path")
        rel = rel.replace("\\", "/")
        if rel.startswith("/") or re.match(r"^[A-Za-z]:", rel):
            raise PathError("absolute paths are not allowed")
        parts = [p for p in rel.split("/") if p not in ("", ".")]
        if any(p == ".." for p in parts):
            raise PathError("'..' is not allowed")
        p = self.root.joinpath(*parts) if parts else self.root
        rp = p.resolve()
        if not any(rp == r or rp.is_relative_to(r) for r in self.allowed_roots()):
            raise PathError("path leaves the workspace")
        return rp

    def rel(self, p):
        return str(Path(p).relative_to(self.root)).replace(os.sep, "/")

    def remove(self, p):
        """Delete p (absolute, unresolved, must be inside the workspace). Symlinks are unlinked, never followed."""
        p = Path(p)
        if not p.absolute().is_relative_to(self.root) or p.absolute() == self.root:
            raise PathError("refusing to delete outside the workspace")
        # the parent chain must be real directories inside the workspace
        if not p.parent.resolve().is_relative_to(self.root.resolve()):
            raise PathError("refusing to delete through a link")
        if p.is_symlink() or p.is_file():
            p.unlink()
        elif p.is_dir():
            shutil.rmtree(p)       # rmtree unlinks symlinks inside, never follows them


# ----------------------------------------------------------------------------- library

def read_json(p, default=None):
    try:
        return json.loads(Path(p).read_text())
    except Exception:
        return default


def capture_kind(d):
    if (d / "project.json").exists():
        return "project"
    if (d / "capture.json").exists():
        return "capture"
    if (d / "sparse/0").exists() or (d / "images").is_dir():
        return "legacy"
    return "unknown"


def find_root(raw):
    """Same rule as ingest.find_root: shallowest project.json, else capture.json / legacy sparse/0."""
    level = [raw]
    for _ in range(4):
        for p in level:
            if (p / "project.json").exists():
                return p
        for p in level:
            if (p / "capture.json").exists() or (p / "sparse/0").exists():
                return p
        level = [c for p in level for c in sorted(p.iterdir()) if c.is_dir() and not c.name.startswith(("__MACOSX", "."))]
    return None


def first_image(d):
    """A cheap thumbnail source for a capture folder."""
    for sub in ("stills", "object/oc_images", "images", "ondevice/material", "pro"):
        f = d / sub
        if f.is_dir():
            try:
                names = sorted(n for n in os.listdir(f) if n.lower().endswith((".jpg", ".jpeg", ".png")))
            except OSError:
                continue
            if sub == "ondevice/material" and "albedo.png" in names:
                return f / "albedo.png"
            if names:
                return f / names[0]
    mov = d / "stream/rgb.mov"
    return mov if mov.exists() else None


def asset_list(ws, item):
    """[(asset_id, kind, name, path, out_dir, pblock)] of an item. A plain capture is a single asset '_'."""
    d = ws.lib / item
    k = capture_kind(d)
    if k == "project":
        pj = read_json(d / "project.json", {}) or {}
        meta = {a.get("id"): a for a in pj.get("assets", []) if isinstance(a, dict)}
        res = []
        adir = d / "assets"
        for a in sorted(adir.iterdir()) if adir.is_dir() else []:
            if not a.is_dir() or not (a / "capture.json").exists():
                continue
            cj = read_json(a / "capture.json", {}) or {}
            pb = cj.get("project") or {}
            m = meta.get(a.name, {})
            res.append((a.name, pb.get("kind") or m.get("kind") or "?", pb.get("name") or m.get("name") or cj.get("name") or a.name,
                        a, ws.out / item / "ingest" / a.name, {**m, **pb, "created": m.get("created") or cj.get("started")}))
        return res
    if k in ("capture", "legacy"):
        cj = read_json(d / "capture.json", {}) or {}
        mode = cj.get("mode")
        kind = {"pro": "reference", "rig": "rig"}.get(mode, "capture") if k == "capture" else "legacy"
        return [("_", kind, cj.get("name") or item, d, ws.out / item / "ingest", {"created": cj.get("started")})]
    return []


def find_asset(ws, item, asset):
    for a in asset_list(ws, item):
        if a[0] == asset:
            return a
    raise PathError(f"no asset {asset!r} in {item!r}")


def check_item(ws, item):
    if not isinstance(item, str) or not item or "/" in item or item.startswith(".") or item != sanitize(item):
        raise PathError("bad item id")
    if not (ws.lib / item).exists():
        raise PathError(f"no item {item!r} in the workspace")
    return ws.lib / item


def list_outputs(ws, base, limit=400):
    """Viewable result files under base (skipping the big intermediate folders)."""
    res = []
    if not base.exists():
        return res
    for dp, dns, fns in os.walk(base, followlinks=False):
        dns[:] = sorted(n for n in dns if n not in SKIP_DIRS and not n.startswith("."))
        depth = len(Path(dp).relative_to(base).parts)
        if depth > 6:
            dns[:] = []
        for fn in sorted(fns):
            ext = Path(fn).suffix.lower()
            if ext in LIST_EXT and not fn.startswith("."):
                p = Path(dp) / fn
                try:
                    size = p.stat().st_size
                except OSError:
                    continue
                res.append({"path": ws.rel(p), "name": str(p.relative_to(base)), "size": size, "view": VIEW_EXT.get(ext),
                            "mtime": p.stat().st_mtime})
                if len(res) >= limit:
                    return res
    return res


PHONE_FILES = ["ondevice/splat/preview.ply", "mesh/mesh.ply", "object/scan.obj", "object/scan_mm.stl", "object/scan_mm.ply",
               "object/model_oc.usdz", "room/room.usdz", "ondevice/material/albedo.png", "ondevice/material/normal.png",
               "ondevice/material/roughness.png", "quality.json"]


def asset_info(ws, item, a, full=False):
    aid, kind, name, path, out, pb = a
    info = {"id": aid, "kind": kind, "name": name, "relocalized": pb.get("relocalized"), "created": pb.get("created"),
            "path": ws.rel(ws.lib / item / ("" if aid == "_" else f"assets/{aid}")), "out": ws.rel(out)}
    img = first_image(path)
    info["thumb"] = ws.rel(ws.lib / item / ("" if aid == "_" else f"assets/{aid}") / img.relative_to(path)) if img else None
    q = read_json(path / "quality.json")
    if isinstance(q, dict):
        info["grade"] = q.get("grade")
        info["issues"] = [i.get("text") for i in q.get("issues", []) if isinstance(i, dict)][:6]
    info["has_report"] = (out / "report.json").exists() or (out / "views.json").exists()
    info["has_material_fit"] = (out / "material" / "material_out.json").exists()
    info["splats"] = [ws.rel(p) for p in sorted((out / "final").glob("*.sog"))] + [ws.rel(p) for p in sorted((out / "final").glob("*.ply"))] \
        if (out / "final").is_dir() else []
    if full:
        cj = read_json(path / "capture.json", {}) or {}
        info["capture"] = {k: cj.get(k) for k in ("name", "mode", "device", "app", "started", "duration_s", "stream", "stills", "room", "mesh")
                           if k in cj}
        if kind == "legacy" and (path / "images").is_dir():
            info["capture"]["images"] = sum(1 for n in os.listdir(path / "images") if n.lower().endswith((".jpg", ".jpeg", ".png")))
        for extra in ("object.json", "fixture.json", "material.json"):
            if (path / extra).exists():
                info[extra.split(".")[0]] = read_json(path / extra)
        base = ws.lib / item / ("" if aid == "_" else f"assets/{aid}")
        info["phone_files"] = [{"path": ws.rel(base / f), "name": f, "view": VIEW_EXT.get(Path(f).suffix.lower()),
                                "size": (path / f).stat().st_size} for f in PHONE_FILES if (path / f).exists()]
        info["outputs"] = list_outputs(ws, out)
        info["stages"] = (["extract"] if (out / ".extracted").exists() else []) + (read_json(out / "stages.json", []) or [])
    return info


def item_summary(ws, e):
    d = e
    k = capture_kind(d)
    s = {"id": e.name, "kind": k, "linked": e.is_symlink(), "name": e.name}
    if k == "project":
        pj = read_json(d / "project.json", {}) or {}
        s["name"] = pj.get("name") or e.name
        s["created"] = pj.get("created")
    elif k == "capture":
        cj = read_json(d / "capture.json", {}) or {}
        s["name"] = cj.get("name") or e.name
        s["created"] = cj.get("started")
        s["mode"] = cj.get("mode")
    try:
        assets = asset_list(ws, e.name)
        s["assets"] = len(assets)
        kinds = {}
        for a in assets:
            kinds[a[1]] = kinds.get(a[1], 0) + 1
        s["kinds"] = kinds
        img = next((first_image(a[3]) for a in assets if first_image(a[3]) and first_image(a[3]).suffix.lower() != ".mov"), None)
        s["thumb"] = ws.rel(e / img.relative_to(d)) if img else None
    except Exception:
        s["assets"] = 0
    s["has_outputs"] = (ws.out / e.name).exists()
    return s


# ----------------------------------------------------------------------------- import

def unique_dir(parent, name):
    name = sanitize(name)
    p = parent / name
    i = 2
    while p.exists() or p.is_symlink():
        p = parent / f"{name}_{i}"
        i += 1
    return p


def extract_zip(ws, zpath, job, fallback_name):
    """Extract a capture/project zip into library/<name>. Guards against zip-slip; reports progress."""
    tmp = ws.lib / f".import-{uuid.uuid4().hex[:8]}"
    tmp.mkdir()
    try:
        try:
            z = zipfile.ZipFile(zpath)
        except zipfile.BadZipFile:
            raise RuntimeError(f"{Path(zpath).name} is not a readable zip file (truncated or corrupt download?)")
        with z:
            infos = z.infolist()
            total = sum(i.file_size for i in infos) or 1
            done = 0
            tr = tmp.resolve()
            for i in infos:
                if job.cancel_flag.is_set():
                    raise RuntimeError("cancelled")
                name = i.filename.replace("\\", "/")
                if name.startswith("/") or ".." in name.split("/") or "\x00" in name:
                    job.log(f"skipping unsafe entry {name!r}")
                    continue
                target = (tmp / name).resolve()
                if not target.is_relative_to(tr):
                    job.log(f"skipping unsafe entry {name!r}")
                    continue
                if (i.external_attr >> 16) & 0o170000 == 0o120000:       # symlink entry
                    job.log(f"skipping symlink entry {name!r}")
                    continue
                if name.endswith("/"):
                    target.mkdir(parents=True, exist_ok=True)
                    continue
                target.parent.mkdir(parents=True, exist_ok=True)
                with z.open(i) as src, open(target, "wb") as dst:
                    while True:
                        b = src.read(4 << 20)
                        if not b:
                            break
                        dst.write(b)
                        done += len(b)
                        job.set_progress(done / total, f"Extracting {done / 1e6:.0f} / {total / 1e6:.0f} MB")
        root = find_root(tmp)
        if root is None:
            raise RuntimeError("No capture or project found in the zip (expected project.json, capture.json or sparse/0)")
        if root == tmp:
            dest_name = fallback_name
        else:
            dest_name = root.name
        dest = unique_dir(ws.lib, dest_name)
        root.rename(dest)
        return dest
    finally:
        if tmp.exists():
            shutil.rmtree(tmp, ignore_errors=True)


# ----------------------------------------------------------------------------- phone

def parse_phone_url(url):
    url = (url or "").strip()
    if not url:
        raise ValueError("Paste the address shown on the phone's Send to PC screen, e.g. http://192.168.1.20:8642/?k=ABC123")
    if not re.match(r"^https?://", url):
        url = "http://" + url
    u = urllib.parse.urlsplit(url)
    if u.scheme not in ("http", "https") or not u.hostname:
        raise ValueError("That doesn't look like the phone's address (expected http://IP:PORT/?k=KEY)")
    k = urllib.parse.parse_qs(u.query).get("k", [""])[0]
    if not k:
        raise ValueError("The address has no key. Copy the whole address from the phone, including ?k=…")
    base = f"{u.scheme}://{u.netloc}"
    return base, k


def phone_error(e, base):
    if isinstance(e, urllib.error.HTTPError):
        if e.code == 403:
            return "The phone rejected the key. Copy the address again from the phone's Send to PC screen."
        if e.code == 404:
            return "The phone says it doesn't have that item any more. Refresh the list."
        return f"The phone answered with an error (HTTP {e.code})."
    r = getattr(e, "reason", e)
    return (f"Couldn't reach the phone at {base} ({r}). Is the Send to PC screen open, and are the phone and this PC "
            f"on the same Wi-Fi?")


def phone_get_json(base, path, k, timeout=6):
    with urllib.request.urlopen(f"{base}{path}?k={urllib.parse.quote(k)}", timeout=timeout) as r:
        return json.loads(r.read().decode("utf-8"))


# ----------------------------------------------------------------------------- jobs

class Job:
    FIELDS = ("id", "tool", "title", "item", "asset", "argv", "out", "status", "created", "started", "ended", "rc", "error",
              "progress", "options", "result")

    def __init__(self, mgr, **kw):
        self.mgr = mgr
        self.id = kw.get("id") or time.strftime("%Y%m%d-%H%M%S-") + uuid.uuid4().hex[:4]
        self.tool = kw.get("tool")
        self.title = kw.get("title", "")
        self.item = kw.get("item")
        self.asset = kw.get("asset")
        self.argv = kw.get("argv")
        self.out = kw.get("out")
        self.status = kw.get("status", "queued")
        self.created = kw.get("created", now())
        self.started = kw.get("started")
        self.ended = kw.get("ended")
        self.rc = kw.get("rc")
        self.error = kw.get("error")
        self.progress = kw.get("progress") or {}
        self.options = kw.get("options") or {}
        self.result = kw.get("result")
        self.func = None
        self.proc = None
        self.cancel_flag = threading.Event()
        self.log_path = mgr.ws.jobs / f"{self.id}.log"
        self._lock = threading.Lock()

    def to_dict(self):
        d = {f: getattr(self, f) for f in self.FIELDS}
        d["elapsed"] = ((self.ended or now()) - self.started) if self.started else None
        d["log_size"] = self.log_path.stat().st_size if self.log_path.exists() else 0
        return d

    def save(self):
        (self.mgr.ws.jobs / f"{self.id}.json").write_text(json.dumps({f: getattr(self, f) for f in self.FIELDS}, indent=1, default=str))

    def log(self, text):
        with self._lock, open(self.log_path, "a", encoding="utf-8", errors="replace") as f:
            f.write(text if text.endswith("\n") else text + "\n")

    def set_progress(self, frac=None, text=None, **kw):
        p = dict(self.progress)
        if frac is not None:
            p["fraction"] = max(0.0, min(1.0, frac))
        if text is not None:
            p["text"] = text
        p.update(kw)
        self.progress = p


class JobManager:
    """Two workers: 'process' (pipeline subprocesses, one at a time) and 'transfer' (downloads/imports)."""

    def __init__(self, ws):
        self.ws = ws
        self.jobs = {}
        self.lock = threading.Lock()
        self.queues = {"process": [], "transfer": []}
        self.cv = threading.Condition(self.lock)
        for f in sorted(ws.jobs.glob("*.json")):
            d = read_json(f)
            if not isinstance(d, dict) or "id" not in d:
                continue
            j = Job(self, **d)
            if j.status in ("queued", "running"):
                j.status = "interrupted"
                j.error = "Studio was closed while this job was queued or running"
                j.ended = j.ended or now()
                j.save()
            self.jobs[j.id] = j
        for lane in self.queues:
            threading.Thread(target=self._worker, args=(lane,), daemon=True).start()

    def lane(self, j):
        return "transfer" if j.tool in ("download", "import") else "process"

    def submit(self, j):
        with self.cv:
            self.jobs[j.id] = j
            j.save()
            self.queues[self.lane(j)].append(j)
            self.cv.notify_all()
        return j

    def list(self):
        with self.lock:
            return sorted((j.to_dict() for j in self.jobs.values()), key=lambda d: d["created"], reverse=True)

    def get(self, jid):
        return self.jobs.get(jid)

    def busy_items(self):
        return {j.item for j in self.jobs.values() if j.status in ("queued", "running")}

    def cancel(self, jid):
        j = self.jobs.get(jid)
        if not j:
            return False
        with self.cv:
            j.cancel_flag.set()
            if j.status == "queued":
                for q in self.queues.values():
                    if j in q:
                        q.remove(j)
                j.status, j.ended = "cancelled", now()
                j.save()
                return True
        if j.status == "running" and j.proc is not None:
            try:
                os.killpg(j.proc.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass

            def hard():
                time.sleep(5)
                if j.proc and j.proc.poll() is None:
                    try:
                        os.killpg(j.proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
            threading.Thread(target=hard, daemon=True).start()
        return True

    def clear_finished(self):
        with self.lock:
            for jid, j in list(self.jobs.items()):
                if j.status not in ("queued", "running"):
                    del self.jobs[jid]
                    for ext in (".json", ".log"):
                        (self.ws.jobs / f"{jid}{ext}").unlink(missing_ok=True)

    def _worker(self, lane):
        while True:
            with self.cv:
                while not self.queues[lane]:
                    self.cv.wait()
                j = self.queues[lane].pop(0)
                j.status, j.started = "running", now()
                j.save()
            try:
                if j.func is not None:
                    j.result = j.func(j)
                    j.status = "cancelled" if j.cancel_flag.is_set() else "done"
                else:
                    self._run_process(j)
            except Exception as e:
                j.status = "cancelled" if j.cancel_flag.is_set() else "failed"
                j.error = str(e) or e.__class__.__name__
                j.log(f"ERROR: {j.error}")
                if not isinstance(e, (RuntimeError, ValueError, PathError)):
                    j.log(traceback.format_exc())
            j.ended = now()
            j.save()

    def _run_process(self, j):
        s = self.ws.settings
        env = dict(os.environ)
        env.update(PYTHONUNBUFFERED="1", LICHTFELD=s["lichtfeld"], SPLAT_TRANSFORM=s["splat_transform"])
        if s.get("ssl_cert_file"):
            env["SSL_CERT_FILE"] = s["ssl_cert_file"]
        if j.out:
            Path(j.out).mkdir(parents=True, exist_ok=True)
        j.log("$ " + " ".join(shlex.quote(a) for a in j.argv))
        snap = None
        if j.tool == "ingest":
            done = read_json(Path(j.out) / "stages.json", []) or []
            frm = j.options.get("from")
            snap = [x for x in done if not frm or STAGES.index(x) < STAGES.index(frm)]
        try:
            j.proc = subprocess.Popen(j.argv, cwd=str(PIPELINE), env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                      stdin=subprocess.DEVNULL, start_new_session=True)
        except OSError as e:
            raise RuntimeError(f"Could not start {j.argv[0]}: {e.strerror}")
        stop = threading.Event()
        if j.tool == "ingest":
            threading.Thread(target=self._watch_ingest, args=(j, snap, stop), daemon=True).start()
        for raw in iter(j.proc.stdout.readline, b""):
            line = ANSI.sub("", raw.decode("utf-8", "replace").rstrip("\r\n"))
            j.log(line)
            if j.tool != "ingest" and line.strip():
                j.set_progress(text=line.strip()[:160])
        j.proc.wait()
        stop.set()
        time.sleep(0.05)
        j.rc = j.proc.returncode
        if j.cancel_flag.is_set():
            j.status, j.error = "cancelled", "Cancelled by you"
        elif j.rc == 0:
            j.status = "done"
            j.set_progress(1.0, "Finished")
        elif (j.tool == "ingest" and j.options.get("until") == "select" and "select" in (read_json(Path(j.out) / "stages.json", []) or [])
              and any("solve.npz" in l for l in self._tail(j, 5))):
            # ingest.py loads solve.npz right after the sfm block even when --until select skipped it
            j.status = "done"
            j.log("[studio] ingest.py stops with a solve.npz error after --until select; the select stage finished, so this run counts as done.")
            j.set_progress(1.0, "Frames picked")
        else:
            j.status = "failed"
            tail = [l for l in self._tail(j, 30) if l.strip()]
            msg = next((l for l in reversed(tail) if not l.startswith((" ", "\t", "Traceback"))), "")
            j.error = f"Exited with code {j.rc}" + (f": {msg.strip()}" if msg else "")

    def _tail(self, j, n):
        try:
            return j.log_path.read_text(errors="replace").splitlines()[-n:]
        except OSError:
            return []

    def _watch_ingest(self, j, snap, stop):
        out = Path(j.out)
        until = j.options.get("until") or "export"
        if j.options.get("no_train"):
            until = "fuse"
        want = STAGES[:STAGES.index(until) + 1]
        sf = out / "stages.json"
        tl = out / "train.log"
        tpos = None
        pct = None
        start = j.started or now()
        while not stop.is_set():
            done = list(snap or [])
            try:
                if sf.exists() and sf.stat().st_mtime >= start - 0.5:
                    done = read_json(sf, done) or done
            except OSError:
                pass
            if (out / ".extracted").exists():
                done = ["extract"] + [d for d in done if d != "extract"]
            cur = next((s for s in want if s not in done), None)
            frac = sum(1 for s in want if s in done) / len(want)
            j.set_progress(frac, f"Stage: {cur}" if cur else "Finishing", stage=cur, stages=want, done=[s for s in want if s in done])
            if cur == "train" and tl.exists():
                try:
                    with open(tl, "rb") as f:
                        if tpos is None:
                            tpos = 0 if tl.stat().st_mtime >= start else tl.stat().st_size
                        f.seek(tpos)
                        chunk = f.read()
                        tpos += len(chunk)
                    for l in re.split(r"[\r\n]+", chunk.decode("utf-8", "replace")):
                        l = ANSI.sub("", l).strip()
                        if l:
                            j.log("[train] " + l)
                            m = TRAIN_PCT.search(l)
                            if m:
                                pct = min(100, int(m.group(1)))
                except OSError:
                    pass
                if pct is not None:
                    j.set_progress((want.index("train") + pct / 100) / len(want), f"Stage: train ({pct}%)")
            stop.wait(1.0)


# ----------------------------------------------------------------------------- job builders

def num(v, typ, name, lo=None, hi=None):
    if v in (None, ""):
        return None
    try:
        x = typ(v)
    except (TypeError, ValueError):
        raise ValueError(f"{name} must be a number")
    if (lo is not None and x < lo) or (hi is not None and x > hi):
        raise ValueError(f"{name} must be between {lo} and {hi}")
    return x


def build_job(ws, mgr, req):
    tool = req.get("tool")
    item = req.get("item")
    asset = req.get("asset") or "_"
    o = req.get("options") or {}
    s = ws.settings
    py = [s["python"], "-I", "-u"]
    extra = shlex.split(o.get("extra") or "")
    if tool == "ingest":
        check_item(ws, item)
        aid, kind, name, path, out, _ = find_asset(ws, item, asset)
        if kind not in ("room", "object", "capture", "legacy", "reference", "rig"):
            raise ValueError(f"ingest makes splats from room/object scans and captures, not from '{kind}' assets")
        argv = py + [str(PIPELINE / "ingest.py"), str(path), "-o", str(out)]
        for key, flag in (("from", "--from"), ("until", "--until")):
            v = o.get(key)
            if v:
                if v not in STAGES:
                    raise ValueError(f"unknown stage {v!r}")
                if key == "until" and v == "extract":
                    raise ValueError("ingest.py can't stop after extract (it needs the select stage); stop after select instead")
                argv += [flag, v]
        if o.get("poses"):
            if o["poses"] not in ("sfm", "arkit"):
                raise ValueError("poses must be sfm or arkit")
            argv += ["--poses", o["poses"]]
        for key, flag, typ, lo, hi in (("max_frames", "--max-frames", int, 3, 5000), ("iters", "--iters", int, 1, 1000000),
                                       ("stride_m", "--stride-m", float, 0.001, 10), ("max_cap", "--max-cap", int, 1000, 50000000)):
            v = num(o.get(key), typ, key, lo, hi)
            if v is not None:
                argv += [flag, str(v)]
        if o.get("no_train"):
            argv.append("--no-train")
        if o.get("train_args"):
            argv += ["--train-args", o["train_args"]]
        argv += extra
        title = f"Ingest {name}" + (f" (until {o['until']})" if o.get("until") else "")
    elif tool == "material":
        check_item(ws, item)
        aid, kind, name, path, out, _ = find_asset(ws, item, asset)
        if kind != "material":
            raise ValueError("material fitting needs a material asset")
        argv = py + [str(PIPELINE / "material.py"), str(path), "-o", str(out)]
        for key, flag, lo, hi in (("texel_mm", "--texel-mm", 0.05, 10), ("crop", "--crop", 0.1, 1.0)):
            v = num(o.get(key), float, key, lo, hi)
            if v is not None:
                argv += [flag, str(v)]
        argv += ["--free-f0"] if o.get("free_f0") else []
        argv += ["--no-align"] if o.get("no_align") else []
        argv += extra
        title = f"Fit material {name}"
    elif tool == "kit":
        d = check_item(ws, item)
        if capture_kind(d) != "project":
            raise ValueError("the room kit needs a project (project.json + assets)")
        out = ws.out / item
        argv = py + [str(PIPELINE / "kit.py"), str(d), "-o", str(out)] + extra
        title = f"Room kit {item}"
    elif tool == "blender":
        check_item(ws, item)
        if not tool_status(s)["blender"]["ok"]:
            raise ValueError(tool_status(s)["blender"]["why"])
        out = ws.out / item
        kitd = out / "kit"
        kit_pending = any(x.tool == "kit" and x.item == item and x.status in ("queued", "running") for x in mgr.jobs.values())
        if not (kitd / "kit.json").exists() and not kit_pending:
            raise ValueError("Build the room kit first (no kit/kit.json yet)")
        argv = [s["blender"], "-b", "--factory-startup", "--python-exit-code", "1", "--python", str(PIPELINE / "blender_build.py"),
                "--", str(kitd), str(out / "room.blend")] + (["--render-check"] if o.get("render_check", True) else [])
        title = f"Blender scene {item}"
    else:
        raise ValueError(f"unknown tool {tool!r}")
    j = Job(mgr, tool=tool, title=title, item=item, asset=asset, argv=argv, out=str(out), options=o)
    return mgr.submit(j)


def submit_download(ws, mgr, url, kind, rid, expected):
    base, k = parse_phone_url(url)
    if kind not in ("project", "capture") or not rid or "/" in rid or rid.startswith("."):
        raise ValueError("bad item")
    path = f"/p/{urllib.parse.quote(rid)}.zip" if kind == "project" else f"/c/{urllib.parse.quote(rid)}.zip"

    def run(j):
        part = ws.dl / f"{sanitize(rid)}.zip.part"
        j.log(f"Downloading {kind} {rid} from {base}")
        try:
            resp = urllib.request.urlopen(f"{base}{path}?k={urllib.parse.quote(k)}", timeout=30)
        except Exception as e:
            raise RuntimeError(phone_error(e, base))
        got, t0, last = 0, now(), 0
        total = int(resp.headers.get("Content-Length") or 0) or int(expected or 0)
        try:
            with resp, open(part, "wb") as f:
                while True:
                    if j.cancel_flag.is_set():
                        raise RuntimeError("cancelled")
                    b = resp.read(1 << 20)
                    if not b:
                        break
                    f.write(b)
                    got += len(b)
                    if now() - last > 0.3:
                        last = now()
                        rate = got / max(1e-3, now() - t0)
                        j.set_progress(min(0.99, got / total) if total else None,
                                       f"Downloaded {got / 1e6:.0f}" + (f" / ~{total / 1e6:.0f}" if total else "") + f" MB at {rate / 1e6:.1f} MB/s")
        except Exception as e:
            part.unlink(missing_ok=True)
            if j.cancel_flag.is_set():
                raise RuntimeError("cancelled")
            raise RuntimeError(f"The download stopped after {got / 1e6:.0f} MB: {e}. Keep the phone awake on the Send to PC screen and try again.")
        j.log(f"Downloaded {got / 1e6:.1f} MB in {now() - t0:.0f} s")
        zpath = part.with_suffix("")          # .zip
        part.rename(zpath)
        try:
            dest = extract_zip(ws, zpath, j, rid)
        finally:
            zpath.unlink(missing_ok=True)
        j.item = dest.name
        j.log(f"Imported as {dest.name}")
        j.set_progress(1.0, f"Imported as {dest.name}")
        return {"item": dest.name}

    j = Job(mgr, tool="download", title=f"Download {kind} {rid}", item=None, options={"kind": kind, "id": rid})
    j.func = run
    return mgr.submit(j)


def submit_import(ws, mgr, path, mode):
    src = Path(os.path.expanduser(path or "")).absolute()
    if not path or not src.exists():
        raise ValueError(f"Nothing found at {path!r}")
    if src.resolve().is_relative_to(ws.root.resolve()):
        raise ValueError("That is already inside the workspace")

    def run(j):
        if src.is_file() and src.suffix.lower() in VIEW_EXT:
            dest = unique_dir(ws.files, src.stem)
            dest = dest.with_name(dest.name + src.suffix.lower())
            dest.symlink_to(src.resolve())
            j.log(f"Linked {src} for viewing as files/{dest.name}")
            j.set_progress(1.0, f"Ready to view: {dest.name}")
            return {"file": ws.rel(dest)}
        if src.is_dir():
            root = find_root(src)
            if root is None:
                raise RuntimeError("No capture or project in that folder (expected project.json, capture.json or sparse/0)")
            dest = unique_dir(ws.lib, root.name)
            if mode == "copy":
                j.set_progress(None, "Copying…")
                shutil.copytree(root, dest, symlinks=True)
            else:
                dest.symlink_to(root.resolve(), target_is_directory=True)
                j.log(f"Linked {root} (not copied; deleting it from Studio only removes the link)")
        elif zipfile.is_zipfile(src):
            dest = extract_zip(ws, src, j, src.stem)
        else:
            if src.suffix.lower() == ".zip":
                raise RuntimeError(f"{src.name} can't be read as a zip: it is probably truncated or corrupt (an unfinished copy or download?)")
            raise RuntimeError(f"{src.name} is not a folder or a zip file")
        j.item = dest.name
        j.log(f"Imported as {dest.name}")
        j.set_progress(1.0, f"Imported as {dest.name}")
        return {"item": dest.name}

    j = Job(mgr, tool="import", title=f"Import {src.name}", options={"path": str(src), "mode": mode})
    j.func = run
    return mgr.submit(j)


# ----------------------------------------------------------------------------- analysis endpoints

def ply_info(p):
    with open(p, "rb") as f:
        head = f.read(65536)
    end = head.find(b"end_header")
    if not head.startswith(b"ply") or end < 0:
        return {"kind": "unknown"}
    h = head[:end].decode("ascii", "replace")
    props = re.findall(r"^property\s+\S+\s+(\S+)$", h, re.M)
    elems = dict((m[0], int(m[1])) for m in re.findall(r"^element\s+(\S+)\s+(\d+)", h, re.M))
    fmt = re.search(r"^format\s+(\S+)", h, re.M)
    if "f_dc_0" in props or "opacity" in props:
        kind = "splat"
    elif elems.get("face", 0) > 0:
        kind = "mesh"
    else:
        kind = "points"
    return {"kind": kind, "vertices": elems.get("vertex", 0), "faces": elems.get("face", 0), "format": fmt.group(1) if fmt else None}


def pose_report(ws, out):
    rep = read_json(out / "report.json")
    res = {"report": rep, "stages": read_json(out / "stages.json", []), "frames": None, "notes": []}
    vj = read_json(out / "views.json")
    npz = out / "solve.npz"
    if vj and npz.exists():
        try:
            import numpy as np
            z = np.load(npz, allow_pickle=False)
            solved = {str(n): p for n, p in zip(z["names"], z["poses"])}
            frames = []
            for i, v in enumerate(vj.get("views", [])):
                c = v.get("c2w")
                if c is None:
                    continue
                a = np.array(c, float).reshape(4, 4)[:3, 3]
                s = solved.get(v["name"])
                err = float(np.linalg.norm(np.asarray(s)[:3, 3] - a)) if s is not None else None
                frames.append({"i": i, "name": v["name"], "group": v.get("group"), "t": v.get("t"), "err_m": err})
            res["frames"] = frames
        except ImportError:
            res["notes"].append("numpy is not available to Studio's Python, so the per-frame plot is off")
        except Exception as e:
            res["notes"].append(f"could not read solve.npz: {e}")
    elif vj and not npz.exists():
        res["notes"].append("Camera re-solve (sfm stage) hasn't run yet")
    if rep is None:
        res["notes"].append("No report.json yet: it is written after the fuse stage")
    return res


def material_report(ws, item, asset):
    aid, kind, name, path, out, _ = find_asset(ws, item, asset)
    base = ws.lib / item / ("" if aid == "_" else f"assets/{aid}")
    od = path / "ondevice/material"
    fit = out / "material"
    r = {"name": name, "kind": kind, "material_json": read_json(path / "material.json"),
         "look_json": read_json(od / "look.json"), "preview_json": read_json(od / "preview.json"),
         "phone_maps": [{"name": f.name, "path": ws.rel(base / "ondevice/material" / f.name)} for f in sorted(od.glob("*.png"))] if od.is_dir() else [],
         "pc_maps": [{"name": f.name, "path": ws.rel(f)} for f in sorted(fit.glob("*.png"))] if fit.is_dir() else [],
         "pc_json": read_json(fit / "material_out.json")}
    return r


def thumb(ws, p):
    """Small JPEG for p (still or video); cached. Falls back to the file itself when OpenCV is missing."""
    key = hashlib.sha1(f"{p}:{p.stat().st_mtime}".encode()).hexdigest()[:20]
    c = ws.cache / "thumbs" / f"{key}.jpg"
    if c.exists():
        return c
    try:
        import cv2
    except ImportError:
        return p if p.suffix.lower() in (".jpg", ".jpeg", ".png") else None
    img = None
    if p.suffix.lower() == ".mov":
        cap = cv2.VideoCapture(str(p))
        ok, img = cap.read()
        cap.release()
        if not ok:
            return None
    else:
        img = cv2.imread(str(p), cv2.IMREAD_COLOR)
    if img is None:
        return None
    h, w = img.shape[:2]
    sc = 360 / max(h, w)
    if sc < 1:
        img = cv2.resize(img, (int(w * sc), int(h * sc)), interpolation=cv2.INTER_AREA)
    cv2.imwrite(str(c), img, [cv2.IMWRITE_JPEG_QUALITY, 82])
    return c


# ----------------------------------------------------------------------------- HTTP

class App:
    def __init__(self, workspace, port, host="127.0.0.1"):
        self.ws = Workspace(workspace)
        self.jobs = JobManager(self.ws)
        self.port = port
        self.host = host

    def allowed_host(self, h):
        if not h:
            return False
        if self.host not in ("127.0.0.1", "localhost", "::1"):
            return True                                   # bound to a LAN address on purpose
        name = h.rsplit(":", 1)[0] if not h.startswith("[") else h.split("]")[0] + "]"
        return name in ("127.0.0.1", "localhost", "[::1]")


class Handler(BaseHTTPRequestHandler):
    server_version = "StrataStudio/1"
    protocol_version = "HTTP/1.1"
    app: App = None

    def log_message(self, fmt, *a):
        if os.environ.get("STUDIO_VERBOSE"):
            sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % a))

    # -- helpers
    def send_json(self, obj, code=200):
        b = json.dumps(obj, default=str).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(b)

    def err(self, msg, code=400):
        self.send_json({"error": msg}, code)

    def body(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n > 1 << 20:
            raise ValueError("request too large")
        raw = self.rfile.read(n) if n else b"{}"
        try:
            return json.loads(raw or b"{}")
        except json.JSONDecodeError:
            raise ValueError("bad JSON")

    def send_file(self, p, ctype=None, cache=False):
        size = p.stat().st_size
        ctype = ctype or mimetypes.guess_type(p.name)[0] or "application/octet-stream"
        if p.suffix.lower() in (".mjs", ".js"):
            ctype = "text/javascript"
        start, end = 0, size - 1
        rng = self.headers.get("Range")
        code = 200
        if rng:
            m = re.match(r"bytes=(\d*)-(\d*)$", rng.strip())
            if m and (m.group(1) or m.group(2)):
                if m.group(1):
                    start = int(m.group(1))
                    end = int(m.group(2)) if m.group(2) else size - 1
                else:
                    start = max(0, size - int(m.group(2)))
                end = min(end, size - 1)
                if start > end:
                    self.send_response(416)
                    self.send_header("Content-Range", f"bytes */{size}")
                    self.send_header("Content-Length", "0")
                    self.end_headers()
                    return
                code = 206
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(end - start + 1))
        self.send_header("Accept-Ranges", "bytes")
        self.send_header("Cache-Control", "max-age=3600" if cache else "no-cache")
        if code == 206:
            self.send_header("Content-Range", f"bytes {start}-{end}/{size}")
        self.end_headers()
        if self.command == "HEAD":
            return
        with open(p, "rb") as f:
            f.seek(start)
            left = end - start + 1
            while left > 0:
                b = f.read(min(1 << 20, left))
                if not b:
                    break
                try:
                    self.wfile.write(b)
                except (BrokenPipeError, ConnectionResetError):
                    return
                left -= len(b)

    def handle(self):
        try:
            super().handle()
        except (ConnectionResetError, BrokenPipeError, TimeoutError):
            pass

    def guard(self):
        a = self.app
        self.close_connection = True if self.command == "POST" else self.close_connection   # unread bodies must not leak into the next request
        if not a.allowed_host(self.headers.get("Host", "")):
            self.err("forbidden host", 403)
            return False
        if self.command == "POST":
            origin = self.headers.get("Origin")
            if origin and not a.allowed_host(urllib.parse.urlsplit(origin).netloc):
                self.err("forbidden origin", 403)
                return False
            if self.headers.get("X-Studio") != "1":
                self.err("missing X-Studio header", 403)
                return False
        return True

    # -- routing
    def do_HEAD(self):
        self.do_GET()

    def do_GET(self):
        if not self.guard():
            return
        u = urllib.parse.urlsplit(self.path)
        q = {k: v[0] for k, v in urllib.parse.parse_qs(u.query).items()}
        path = urllib.parse.unquote(u.path)
        try:
            self.route_get(path, q)
        except PathError as e:
            self.err(str(e), 404 if "no " in str(e) else 403)
        except (ValueError, RuntimeError) as e:
            self.err(str(e))
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception as e:
            traceback.print_exc()
            self.err(f"internal error: {e}", 500)

    def do_POST(self):
        if not self.guard():
            return
        path = urllib.parse.unquote(urllib.parse.urlsplit(self.path).path)
        try:
            self.route_post(path, self.body())
        except PathError as e:
            self.err(str(e), 403)
        except (ValueError, RuntimeError) as e:
            self.err(str(e))
        except Exception as e:
            traceback.print_exc()
            self.err(f"internal error: {e}", 500)

    def route_get(self, path, q):
        ws, jm = self.app.ws, self.app.jobs
        if path in ("/", "/index.html"):
            return self.send_file(STATIC / "index.html")
        if path.startswith("/static/"):
            rel = path[len("/static/"):]
            p = (STATIC / rel).resolve()
            if not p.is_relative_to(STATIC.resolve()) or not p.is_file():
                return self.err("not found", 404)
            return self.send_file(p, cache=rel.startswith("vendor/"))
        if path.startswith("/files/"):
            p = ws.safe(path[len("/files/"):])
            if not p.is_file():
                return self.err("no such file", 404)
            return self.send_file(p)
        if path == "/api/state":
            return self.send_json({"workspace": str(ws.root), "settings": ws.settings, "tools": tool_status(ws.settings),
                                   "defaults": default_settings(), "stages": STAGES, "pipeline": str(PIPELINE)})
        if path == "/api/library":
            items = [item_summary(ws, e) for e in sorted(ws.lib.iterdir(), key=lambda e: e.name)
                     if not e.name.startswith(".") and (e.is_dir())]
            busy = jm.busy_items()
            for i in items:
                i["busy"] = i["id"] in busy
            return self.send_json(items)
        if path == "/api/files":
            res = []
            for e in sorted(ws.files.iterdir()):
                try:
                    res.append({"path": ws.rel(e), "name": e.name, "size": e.stat().st_size, "view": VIEW_EXT.get(e.suffix.lower()),
                                "target": str(e.resolve())})
                except OSError:
                    res.append({"path": ws.rel(e), "name": e.name, "missing": True})
            return self.send_json(res)
        if path == "/api/item":
            item = q.get("id", "")
            d = check_item(ws, item)
            s = item_summary(ws, d)
            s["assets"] = [asset_info(ws, item, a) for a in asset_list(ws, item)]
            s["project"] = read_json(d / "project.json")
            s["outputs"] = list_outputs(ws, ws.out / item)
            s["kit"] = (ws.out / item / "kit/kit.json").exists()
            s["blend"] = (ws.out / item / "room.blend").exists()
            s["busy"] = item in jm.busy_items()
            s["kit_pending"] = any(j.tool == "kit" and j.item == item and j.status in ("queued", "running") for j in jm.jobs.values())
            return self.send_json(s)
        if path == "/api/asset":
            item = q.get("item", "")
            check_item(ws, item)
            return self.send_json(asset_info(ws, item, find_asset(ws, item, q.get("asset") or "_"), full=True))
        if path == "/api/pose":
            item = q.get("item", "")
            check_item(ws, item)
            a = find_asset(ws, item, q.get("asset") or "_")
            return self.send_json(pose_report(ws, a[4]))
        if path == "/api/material":
            item = q.get("item", "")
            check_item(ws, item)
            return self.send_json(material_report(ws, item, q.get("asset") or "_"))
        if path == "/api/plyinfo":
            p = ws.safe(q.get("path", ""))
            return self.send_json({**ply_info(p), "size": p.stat().st_size})
        if path == "/api/thumb":
            p = ws.safe(q.get("path", ""))
            t = thumb(ws, p) if p.is_file() else None
            if t is None:
                return self.err("no thumbnail", 404)
            return self.send_file(t, "image/jpeg" if t.suffix == ".jpg" else None)
        if path == "/api/jobs":
            return self.send_json(jm.list())
        m = re.match(r"^/api/jobs/([A-Za-z0-9-]+)$", path)
        if m:
            j = jm.get(m.group(1))
            if not j:
                return self.err("no such job", 404)
            off = int(q.get("offset") or 0)
            text = ""
            if j.log_path.exists():
                with open(j.log_path, "rb") as f:
                    f.seek(off)
                    data = f.read(1 << 20)
                text = data.decode("utf-8", "replace")
                off += len(data)
            return self.send_json({"job": j.to_dict(), "text": text, "offset": off})
        if path == "/api/phone/list":
            base, k = parse_phone_url(q.get("url", ""))
            try:
                projects = phone_get_json(base, "/api/projects", k)
                captures = phone_get_json(base, "/api/captures", k)
            except Exception as e:
                return self.err(phone_error(e, base), 502)
            if ws.settings.get("phone_url") != q.get("url"):
                ws.save_settings({"phone_url": q.get("url", "")})
            return self.send_json({"base": base, "projects": projects, "captures": captures})
        if path == "/api/browse":
            p = Path(os.path.expanduser(q.get("path") or "~")).absolute()
            if p.is_file():
                p = p.parent
            if not p.is_dir():
                return self.err(f"{p} is not a folder")
            ents = []
            try:
                for e in sorted(p.iterdir(), key=lambda e: e.name.lower()):
                    if e.name.startswith("."):
                        continue
                    try:
                        if e.is_dir():
                            ents.append({"name": e.name, "dir": True, "capture": capture_kind(e) if capture_kind(e) != "unknown" else None})
                        elif e.suffix.lower() in (".zip", ".ply", ".sog", ".glb", ".stl", ".obj"):
                            ents.append({"name": e.name, "dir": False, "size": e.stat().st_size})
                    except OSError:
                        pass
            except PermissionError:
                return self.err(f"No permission to read {p}")
            return self.send_json({"path": str(p), "parent": str(p.parent), "entries": ents[:2000],
                                   "here": capture_kind(p) if capture_kind(p) != "unknown" else None})
        return self.err("not found", 404)

    def route_post(self, path, b):
        ws, jm = self.app.ws, self.app.jobs
        if path == "/api/settings":
            ws.save_settings(b)
            return self.send_json({"settings": ws.settings, "tools": tool_status(ws.settings)})
        if path == "/api/jobs":
            j = build_job(ws, jm, b)
            return self.send_json(j.to_dict())
        m = re.match(r"^/api/jobs/([A-Za-z0-9-]+)/cancel$", path)
        if m:
            if not jm.cancel(m.group(1)):
                return self.err("no such job", 404)
            return self.send_json({"ok": True})
        if path == "/api/jobs/clear":
            jm.clear_finished()
            return self.send_json({"ok": True})
        if path == "/api/phone/download":
            j = submit_download(ws, jm, b.get("url", ""), b.get("kind"), b.get("id"), b.get("bytes"))
            return self.send_json(j.to_dict())
        if path == "/api/import":
            j = submit_import(ws, jm, b.get("path", ""), b.get("mode", "link"))
            return self.send_json(j.to_dict())
        if path == "/api/delete" and b.get("what") == "file":
            name = b.get("name", "")
            p = ws.files / name
            if "/" in name or name.startswith(".") or not p.is_symlink():
                raise PathError("no such file link")
            ws.remove(p)
            return self.send_json({"ok": True})
        if path == "/api/delete":
            item = b.get("item", "")
            d = check_item(ws, item)
            if item in jm.busy_items():
                raise ValueError("A job for this item is queued or running; cancel it first")
            what = b.get("what")
            if what == "outputs":
                if (ws.out / item).exists():
                    ws.remove(ws.out / item)
            elif what == "item":
                ws.remove(ws.lib / item)
                if (ws.out / item).exists():
                    ws.remove(ws.out / item)
            else:
                raise ValueError("what must be 'outputs' or 'item'")
            return self.send_json({"ok": True, "linked_kept": d.is_symlink()})
        return self.err("not found", 404)


def make_server(workspace, port=8765, host="127.0.0.1"):
    app = App(workspace, port, host)
    handler = type("H", (Handler,), {"app": app})
    srv = ThreadingHTTPServer((host, port), handler)
    srv.daemon_threads = True
    app.port = srv.server_address[1]
    return srv, app


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=8765)
    ap.add_argument("--host", default="127.0.0.1", help="bind address (default 127.0.0.1: this PC only)")
    ap.add_argument("--workspace", default=str(Path.home() / "StrataStudio"))
    ap.add_argument("--no-browser", action="store_true")
    a = ap.parse_args()
    try:
        srv, app = make_server(a.workspace, a.port, a.host)
    except OSError as e:
        sys.exit(f"Cannot listen on {a.host}:{a.port}: {e.strerror}. Is Studio already running? Try --port {a.port + 1}")
    url = f"http://{'127.0.0.1' if a.host in ('0.0.0.0', '::') else a.host}:{app.port}/"
    print(f"Strata Studio: {url}  (workspace {app.ws.root})  Ctrl+C to stop", flush=True)
    if a.host not in ("127.0.0.1", "localhost", "::1"):
        print("WARNING: listening beyond this PC; anyone on the network can run jobs.", flush=True)
    if not a.no_browser:
        threading.Timer(0.5, lambda: webbrowser.open(url)).start()
    try:
        srv.serve_forever()
    except KeyboardInterrupt:
        print("stopping; cancelling running jobs")
        for j in list(app.jobs.jobs.values()):
            if j.status == "running":
                app.jobs.cancel(j.id)
        time.sleep(0.5)


if __name__ == "__main__":
    main()
