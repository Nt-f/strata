#!/usr/bin/env python3
"""Cross-language check: the Swift core's zip + depth.bin must be readable by Python/ingest.py.

    verify_core.py DIR      (DIR = STRATA_TEST_OUT used by `swift test`)
"""
import sys, zipfile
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
print("verify_core: OK -", len(names), "zip members,", len(recs), "depth records")
