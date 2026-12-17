#!/usr/bin/env python3
"""Cross-language check: the Swift core's zip + depth.bin must be readable by Python/ingest.py.

    verify_core.py DIR      (DIR = STRATA_TEST_OUT used by `swift test`)
"""
import json, sys, zipfile
from pathlib import Path
import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ingest  # noqa: E402

d = Path(sys.argv[1])
z = zipfile.ZipFile(d / "test.zip")
assert z.testzip() is None, "CRC mismatch"
names = z.namelist()
assert names == ["capture.json", "stream/depth.bin", "stream/big.bin", "stills/üñí.txt"], names
assert z.read("stream/big.bin") == (d / "big.bin").read_bytes()
recs = ingest.read_depth_bin(d / "depth.bin")
assert sorted(recs) == [0, 1, 2], sorted(recs)
t, dep, conf = recs[1]
assert abs(t - (100 + 1 / 60)) < 1e-12
k = np.arange(256 * 192)
want = ((k % 256) * 0.01 + (k // 256) * 0.001).reshape(192, 256)
assert np.abs(dep - want).max() < 2e-3, np.abs(dep - want).max()
assert (conf.reshape(-1) == k % 3).all()
imu = ingest.read_imu_bin(d / "imu.bin")
assert abs(imu["accel"][0][0] - 5.25) < 1e-12 and np.allclose(imu["accel"][1][0][:3], [0.1, -0.98, 0.02])
assert np.allclose(imu["motion"][1][0][4:7], [0, -1, 0]) and np.isclose(imu["motion"][1][0][12], 0.3)
fp = ingest.read_features_bin(d / "features.bin")
t, ids, xyz = fp[7]
assert t == 9.5 and list(ids) == [42, 1 << 40] and np.allclose(xyz, [[1, 2, 3], [-4, -5, -6]])
# project.json written by Swift parses with the documented fields
pj = json.load(open(d / "project.json"))
assert pj["format"] == "strata-project" and pj["version"] == 1, pj
assert pj["assets"][0]["kind"] == "fixture" and pj["anchor"] == pj["assets"][0]["id"], pj

# upright-box yaw convention: right-handed about +Y, local x = (cos, 0, -sin), local z = (sin, 0, cos)
bj = json.load(open(d / "box.json"))
b = bj["box"]; c, s_ = np.cos(b["yaw"]), np.sin(b["yaw"])
R = np.array([[c, 0, s_], [0, 1, 0], [-s_, 0, c]])                # standard right-handed R_y(yaw)
corner = np.array(b["center"]) + R @ (np.array(b["size"]) / 2 * np.array([1, -1, 1]))
assert np.allclose(corner, bj["corner_px_ny_pz"], atol=1e-9), (corner, bj["corner_px_ny_pz"])
# in Blender (ARKit (x,y,z) -> Blender (x,-z,y)) the same box is rotation_euler.z = yaw
def to_bl(p): return np.array([p[0], -p[2], p[1]])
Rz = np.array([[c, -s_, 0], [s_, c, 0], [0, 0, 1]])
local_bl = to_bl(np.array(b["size"]) / 2 * np.array([1, -1, 1]))
assert np.allclose(to_bl(np.array(b["center"])) + Rz @ local_bl, to_bl(corner), atol=1e-9)

# object mesh crop: Swift (ObjectMesh.crop) must match kit.py crop_object_mesh triangle for triangle
if (d / "objmesh_box.json").exists():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import kit
    V, F = kit.read_ply(d / "objmesh_scene_mm.ply")
    Vk, Fk, st = kit.crop_object_mesh(np.asarray(V, float) / 1000, np.asarray(F), json.load(open(d / "objmesh_box.json")))
    S, SF = kit.read_ply(d / "objmesh_crop_mm.ply")
    a = np.sort(np.asarray(Vk)[np.asarray(Fk)].reshape(-1, 9).round(2), axis=0)
    b2 = np.sort(np.asarray(S, float)[np.asarray(SF)].reshape(-1, 9).round(2), axis=0)
    assert a.shape == b2.shape and np.abs(a - b2).max() < 0.05, ("object mesh crop differs", a.shape, b2.shape)
    print("object mesh crop matches kit.py:", len(a), "triangles")

# quality grade: Python (quality.py) must agree with Swift (Quality.swift)
if (d / "quality_swift.json").exists():
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import quality
    py = quality.report(d / "quality_frames.jsonl")
    sw = json.load(open(d / "quality_swift.json"))
    for k in ("frames", "poseJumps", "gaps", "grade"):
        assert py[k] == sw[k], ("quality", k, py[k], sw[k])
    for k in ("duration", "fps", "trackingNormal", "depthFraction", "tooFastFraction", "pathLength", "score"):
        assert abs(py[k] - sw[k]) < 1e-6, ("quality", k, py[k], sw[k])
    assert [i["text"] for i in py["issues"]] == [i["text"] for i in sw["issues"]], (py["issues"], sw["issues"])
    print("quality report matches Swift:", py["grade"], py["score"])

print("verify_core: OK -", len(names), "zip members,", len(recs), "depth records")
