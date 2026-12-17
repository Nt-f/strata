#!/usr/bin/env python3
"""API tests for Strata Studio: synthetic project, loopback fake phone, no GPU, no network.

    python3 pipeline/studio/test_studio.py          (needs numpy + opencv, like tests/make_kit_synthetic.py)
"""
import http.client
import io
import json
import os
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
import zipfile
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import studio  # noqa: E402

PROJECT = "Bedroom_20261217_150412"


def zip_dir(d, prefix):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_STORED) as z:
        for p in sorted(Path(d).rglob("*")):
            if p.is_file():
                z.write(p, f"{prefix}/{p.relative_to(d)}")
    return buf.getvalue()


class FakePhone(BaseHTTPRequestHandler):
    """Mimics App/Sources/Storage/TransferServer.swift: key check, JSON lists, zips without Content-Length."""
    key = "KEY123"
    project_zip = b""

    def log_message(self, *a):
        pass

    def do_GET(self):
        u = urllib.parse.urlsplit(self.path)
        q = urllib.parse.parse_qs(u.query)
        if q.get("k", [""])[0] != self.key:
            body = b"missing or wrong key (?k=...)"
            self.send_response(403)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if u.path == "/api/projects":
            body = json.dumps([{"id": PROJECT, "name": "Bedroom", "bytes": len(self.project_zip)}]).encode()
        elif u.path == "/api/captures":
            body = b"[]"
        elif u.path == f"/p/{PROJECT}.zip":
            self.send_response(200)
            self.send_header("Content-Type", "application/zip")
            self.send_header("Connection", "close")
            self.end_headers()
            for i in range(0, len(self.project_zip), 65536):
                self.wfile.write(self.project_zip[i:i + 65536])
            self.close_connection = True
            return
        else:
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class StudioTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory(prefix="studio-test-")
        t = Path(cls.tmp.name)
        cls.synth = t / "synth"
        subprocess.run([sys.executable, str(HERE.parent / "tests/make_kit_synthetic.py"), str(cls.synth)], check=True,
                       stdout=subprocess.DEVNULL)
        cls.ws = t / "ws"
        cls.srv, cls.app = studio.make_server(cls.ws, 0)
        cls.app.ws.save_settings({"python": sys.executable})      # system python has numpy/opencv for kit.py
        threading.Thread(target=cls.srv.serve_forever, daemon=True).start()
        cls.port = cls.app.port
        FakePhone.project_zip = zip_dir(cls.synth / PROJECT, PROJECT)
        cls.phone = ThreadingHTTPServer(("127.0.0.1", 0), FakePhone)
        threading.Thread(target=cls.phone.serve_forever, daemon=True).start()
        cls.phone_url = f"http://127.0.0.1:{cls.phone.server_address[1]}/?k={FakePhone.key}"
        cls.outside = t / "outside"
        cls.outside.mkdir()
        (cls.outside / "secret.txt").write_text("secret")

    @classmethod
    def tearDownClass(cls):
        cls.srv.shutdown()
        cls.phone.shutdown()
        cls.tmp.cleanup()

    # -- helpers
    def req(self, method, path, body=None, headers=None):
        c = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        h = {"Host": f"127.0.0.1:{self.port}"}
        if method == "POST":
            h.update({"X-Studio": "1", "Content-Type": "application/json"})
        h.update(headers or {})
        c.request(method, path, body=json.dumps(body) if body is not None else None, headers=h)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, data

    def get(self, path):
        s, d = self.req("GET", path)
        return s, (json.loads(d) if d[:1] in (b"{", b"[") else d)

    def post(self, path, body):
        s, d = self.req("POST", path, body)
        return s, json.loads(d)

    def wait_job(self, jid, timeout=180):
        t0 = time.time()
        while time.time() - t0 < timeout:
            s, d = self.get(f"/api/jobs/{jid}")
            if d["job"]["status"] not in ("queued", "running"):
                return d["job"]
            time.sleep(0.2)
        self.fail(f"job {jid} did not finish")

    def ensure_project(self):
        if not (self.ws / "library" / PROJECT).exists():
            s, j = self.post("/api/phone/download", {"url": self.phone_url, "kind": "project", "id": PROJECT})
            self.assertEqual(s, 200, j)
            job = self.wait_job(j["id"])
            self.assertEqual(job["status"], "done", job)

    # -- tests
    def test_01_state_and_static(self):
        s, d = self.get("/api/state")
        self.assertEqual(s, 200)
        self.assertIn("tools", d)
        self.assertEqual(d["stages"], studio.STAGES)
        s, d = self.req("GET", "/")
        self.assertEqual(s, 200)
        self.assertIn(b"Strata Studio", d)
        s, d = self.req("GET", "/static/vendor/playcanvas.min.mjs")
        self.assertEqual(s, 200)
        s, _ = self.req("GET", "/static/../studio.py")
        self.assertEqual(s, 404)

    def test_02_guards(self):
        s, _ = self.req("GET", "/api/state", headers={"Host": "evil.example:80"})
        self.assertEqual(s, 403)
        c = http.client.HTTPConnection("127.0.0.1", self.port)
        c.request("POST", "/api/settings", body="{}", headers={"Content-Type": "application/json"})
        self.assertEqual(c.getresponse().status, 403)                       # no X-Studio header
        s, _ = self.req("POST", "/api/settings", {}, headers={"Origin": "http://evil.example"})
        self.assertEqual(s, 403)

    def test_03_traversal(self):
        (self.ws / "out").mkdir(exist_ok=True)
        link = self.ws / "out" / "escape"
        if not link.exists():
            link.symlink_to(self.outside)
        for p in ["/files/../outside/secret.txt", "/files/%2e%2e/%2e%2e/etc/passwd", "/files//etc/passwd",
                  "/files/out/escape/secret.txt", "/api/thumb?path=..%2F..%2Fetc%2Fpasswd", "/api/plyinfo?path=/etc/passwd",
                  "/files/out/..%2F..%2Fetc/passwd"]:
            s, d = self.req("GET", p)
            self.assertIn(s, (403, 404), p)
            self.assertNotIn(b"secret", d)
            self.assertNotIn(b"root:", d)
        s, d = self.get("/api/item?id=..")
        self.assertIn(s, (403, 404))
        s, d = self.post("/api/delete", {"item": "../outside", "what": "item"})
        self.assertEqual(s, 403)
        self.assertTrue((self.outside / "secret.txt").exists())
        link.unlink()

    def test_04_phone(self):
        s, d = self.get(f"/api/phone/list?url={urllib.parse.quote(self.phone_url)}")
        self.assertEqual(s, 200, d)
        self.assertEqual(d["projects"][0]["id"], PROJECT)
        bad = self.phone_url.replace(FakePhone.key, "WRONG")
        s, d = self.get(f"/api/phone/list?url={urllib.parse.quote(bad)}")
        self.assertEqual(s, 502)
        self.assertIn("rejected the key", d["error"])
        s, d = self.get(f"/api/phone/list?url={urllib.parse.quote('http://127.0.0.1:9/?k=x')}")
        self.assertIn("Couldn't reach the phone", d["error"])
        s, d = self.get("/api/phone/list?url=http%3A%2F%2F1.2.3.4%3A8642%2F")
        self.assertIn("no key", d["error"])
        self.ensure_project()
        s, items = self.get("/api/library")
        self.assertIn(PROJECT, [i["id"] for i in items])

    def test_05_project_page(self):
        self.ensure_project()
        s, d = self.get(f"/api/item?id={PROJECT}")
        self.assertEqual(s, 200)
        self.assertEqual(d["kind"], "project")
        kinds = {a["kind"] for a in d["assets"]}
        self.assertTrue({"room", "object", "fixture", "photos", "material"} <= kinds, kinds)
        thumbs = [a["thumb"] for a in d["assets"] if a["thumb"]]
        self.assertTrue(thumbs)
        s, img = self.req("GET", "/api/thumb?path=" + urllib.parse.quote(thumbs[0]))
        self.assertEqual(s, 200)
        self.assertTrue(img[:2] == b"\xff\xd8" or img[:4] == b"\x89PNG")
        desk = next(a for a in d["assets"] if a["kind"] == "object")
        s, a = self.get(f"/api/asset?item={PROJECT}&asset={desk['id']}")
        self.assertEqual(s, 200)
        self.assertIn("object", a)

    def test_06_kit_job_and_outputs(self):
        self.ensure_project()
        s, j = self.post("/api/jobs", {"tool": "kit", "item": PROJECT})
        self.assertEqual(s, 200, j)
        job = self.wait_job(j["id"])
        self.assertEqual(job["status"], "done", job)
        self.assertTrue((self.ws / "out" / PROJECT / "kit/kit.json").exists())
        s, log = self.get(f"/api/jobs/{j['id']}?offset=0")
        self.assertIn("kit.py", log["text"])
        s, d = self.get(f"/api/item?id={PROJECT}")
        self.assertTrue(d["kit"])
        self.assertTrue(any(o["name"] == "kit/kit.json" for o in d["outputs"]))
        stl = next((o for o in d["outputs"] if o["name"].endswith(".stl")), None)
        if stl:
            s, f = self.req("GET", "/files/" + urllib.parse.quote(stl["path"]), headers={"Range": "bytes=0-9"})
            self.assertEqual(s, 206)
            self.assertEqual(len(f), 10)
        # bad requests are refused in words
        s, e = self.post("/api/jobs", {"tool": "material", "item": PROJECT, "asset": desk_id(d)})
        self.assertEqual(s, 400)
        self.assertIn("material asset", e["error"])
        s, e = self.post("/api/jobs", {"tool": "rm -rf", "item": PROJECT})
        self.assertEqual(s, 400)
        s, e = self.post("/api/jobs", {"tool": "ingest", "item": PROJECT, "asset": desk_id(d), "options": {"until": "nope"}})
        self.assertEqual(s, 400)

    def test_07_cancel(self):
        mgr = self.app.jobs
        j = studio.Job(mgr, tool="test", title="sleep", item="x",
                       argv=[sys.executable, "-c", "import time,subprocess,sys;print('started',flush=True);"
                             "subprocess.Popen([sys.executable,'-c','import time;time.sleep(120)']);time.sleep(120)"])
        mgr.submit(j)
        t0 = time.time()
        while j.status != "running" or "started" not in (j.log_path.read_text() if j.log_path.exists() else ""):
            time.sleep(0.1)
            self.assertLess(time.time() - t0, 60)
        s, _ = self.post(f"/api/jobs/{j.id}/cancel", {})
        self.assertEqual(s, 200)
        done = self.wait_job(j.id, 15)
        self.assertEqual(done["status"], "cancelled")

    def test_08_pose_and_material(self):
        import numpy as np
        self.ensure_project()
        s, d = self.get(f"/api/item?id={PROJECT}")
        room = next(a for a in d["assets"] if a["kind"] == "room")
        out = self.ws / room["out"]
        out.mkdir(parents=True, exist_ok=True)
        views, names, poses = [], [], []
        for i in range(5):
            c2w = np.eye(4)
            c2w[:3, 3] = [i * 0.1, 0, 0]
            views.append({"name": f"{i:04d}.jpg", "c2w": c2w.reshape(-1).tolist(), "group": "stream", "t": i})
            sol = c2w.copy()
            sol[:3, 3] += [0, 0.01 * i, 0]
            names.append(f"{i:04d}.jpg")
            poses.append(sol)
        (out / "views.json").write_text(json.dumps({"name": "Room", "views": views}))
        np.savez(out / "solve.npz", names=np.array(names), poses=np.array(poses), sfm_pts=np.zeros((0, 3)),
                 sfm_cols=np.zeros((0, 3), np.uint8), cams=json.dumps({}))
        (out / "report.json").write_text(json.dumps({"sfm": {"scale": 1.0, "registered": 5, "total": 5, "rejected": 0,
                                                             "arkit_drift_m": {"median": 0.02, "p90": 0.035, "max": 0.04},
                                                             "arkit_drift_deg": {"median": 0.5, "p90": 1.0}}}))
        s, p = self.get(f"/api/pose?item={PROJECT}&asset={room['id']}")
        self.assertEqual(s, 200, p)
        errs = [f["err_m"] for f in p["frames"]]
        self.assertTrue(np.allclose(errs, [0, 0.01, 0.02, 0.03, 0.04]), errs)
        self.assertEqual(p["report"]["sfm"]["registered"], 5)
        mat = next(a for a in d["assets"] if a["kind"] == "material")
        od = self.ws / mat["path"] / "ondevice/material"
        od.mkdir(parents=True, exist_ok=True)
        (od / "look.json").write_text(json.dumps({"tile_cm": 30, "rotation_deg": 90, "source": "pc"}))
        mo = self.ws / mat["out"] / "material"
        mo.mkdir(parents=True, exist_ok=True)
        src = next((self.synth / "ingest_out").glob("*/material"))
        for f in src.iterdir():
            (mo / f.name).write_bytes(f.read_bytes())
        s, m = self.get(f"/api/material?item={PROJECT}&asset={mat['id']}")
        self.assertEqual(s, 200, m)
        self.assertEqual(m["look_json"]["tile_cm"], 30)
        self.assertTrue(any(x["name"] == "albedo.png" for x in m["pc_maps"]))
        self.assertIsNotNone(m["material_json"])

    def test_09_import_link_zip_slip_and_delete(self):
        src = self.synth / PROJECT / "assets"
        room = next(p for p in src.iterdir() if p.name.startswith("room"))
        s, j = self.post("/api/import", {"path": str(room), "mode": "link"})
        self.assertEqual(s, 200, j)
        job = self.wait_job(j["id"])
        self.assertEqual(job["status"], "done", job)
        item = job["item"]
        self.assertTrue((self.ws / "library" / item).is_symlink())
        s, d = self.get(f"/api/item?id={item}")
        self.assertEqual(s, 200)
        s, _ = self.post("/api/delete", {"item": item, "what": "item"})
        self.assertEqual(s, 200)
        self.assertFalse((self.ws / "library" / item).exists())
        self.assertTrue((room / "capture.json").exists(), "deleting a linked item must not touch the original")
        # zip-slip
        evil = Path(self.tmp.name) / "evil.zip"
        with zipfile.ZipFile(evil, "w") as z:
            z.writestr("cap/capture.json", json.dumps({"format": "strata-capture", "version": 1, "name": "evil"}))
            z.writestr("../../escaped.txt", "x")
            z.writestr("cap/../../../escaped2.txt", "x")
        s, j = self.post("/api/import", {"path": str(evil)})
        job = self.wait_job(j["id"])
        self.assertEqual(job["status"], "done", job)
        self.assertFalse(any(Path(self.tmp.name).rglob("escaped*.txt")))
        # a loose splat/mesh file is linked for viewing; its folder-mates stay unreachable
        stl = self.outside / "part.stl"
        stl.write_bytes(b"\0" * 80 + (0).to_bytes(4, "little"))
        s, j = self.post("/api/import", {"path": str(stl)})
        job = self.wait_job(j["id"])
        self.assertEqual(job["status"], "done", job)
        s, files = self.get("/api/files")
        self.assertEqual([f["name"] for f in files], ["part.stl"])
        s, d = self.req("GET", "/files/files/part.stl")
        self.assertEqual(s, 200)
        s, d = self.req("GET", "/files/files/part.stl/../secret.txt")
        self.assertIn(s, (403, 404))
        s, _ = self.post("/api/delete", {"what": "file", "name": "part.stl"})
        self.assertEqual(s, 200)
        self.assertTrue(stl.exists())
        # a truncated zip fails in words
        bad = Path(self.tmp.name) / "bad.zip"
        bad.write_bytes(b"PK\x03\x04garbage")
        s, j = self.post("/api/import", {"path": str(bad)})
        job = self.wait_job(j["id"])
        self.assertEqual(job["status"], "failed")
        self.assertIn("truncated or corrupt", job["error"])


def desk_id(item):
    return next(a["id"] for a in item["assets"] if a["kind"] == "object")


if __name__ == "__main__":
    unittest.main(verbosity=2)
