#!/usr/bin/env python3
"""results.py round trip against ingest.py's own conventions (run with the pipeline venv: imports ingest).

A capture whose ARKit poses drifted is "solved" the way ingest stores it (c2w, OpenCV camera axes, session
world); a splat point is written in ingest's output world. The bundle must give back the corrected poses in
the phone's convention and map the splat point back to the session frame.
"""
import json, math, sys, tempfile, zipfile
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import ingest  # noqa: E402
import results  # noqa: E402


def rot(axis, deg):
    a = math.radians(deg)
    c, s = math.cos(a), math.sin(a)
    x, y, z = np.asarray(axis, float) / np.linalg.norm(axis)
    return np.array([[c + x * x * (1 - c), x * y * (1 - c) - z * s, x * z * (1 - c) + y * s],
                     [y * x * (1 - c) + z * s, c + y * y * (1 - c), y * z * (1 - c) - x * s],
                     [z * x * (1 - c) - y * s, z * y * (1 - c) + x * s, c + z * z * (1 - c)]])


def main():
    fails = []

    def check(n, ok, d):
        print(("  ok   " if ok else "  FAIL ") + n + " (" + d + ")")
        if not ok:
            fails.append(n)

    check("FLIP/WORLD match ingest", np.allclose(results.FLIP, ingest.FLIP) and np.allclose(results.WORLD, ingest.WORLD), "")
    rng = np.random.default_rng(3)
    work = Path(tempfile.mkdtemp(prefix="results_"))
    out, cap = work / "out", work / "cap"
    out.mkdir(); cap.mkdir()
    names, solved, views, truth = [], [], [], {}
    for i in range(6):
        true = np.eye(4)
        true[:3, :3] = rot(rng.normal(size=3), rng.uniform(0, 180))
        true[:3, 3] = rng.uniform(-2, 2, 3)
        drift = np.eye(4)
        drift[:3, :3] = rot(rng.normal(size=3), 1.5)
        drift[:3, 3] = rng.normal(0, 0.03, 3)
        recorded = drift @ true                                   # what the phone saved
        n = "h_%06d.jpg" % i
        names.append(n)
        solved.append(true @ ingest.FLIP)                         # ingest: View.c2w_cv after the solve
        views.append({"name": n, "group": "still", "t": i * 0.5, "c2w": recorded.reshape(-1).tolist()})
        truth[i] = true
    np.savez(out / "solve.npz", names=np.array(names), poses=np.array(solved))
    (out / "views.json").write_text(json.dumps({"name": "Desk", "views": views}))
    # a "trained splat": one vertex at a known session-frame point, written in ingest's output world
    p_session = np.array([0.4, 1.2, -0.7])
    q = (ingest.WORLD @ np.append(p_session, 1))[:3]
    (out / "final").mkdir()
    ply = out / "final" / "Desk.ply"
    ply.write_bytes(b"ply\nformat binary_little_endian 1.0\nelement vertex 1\nproperty float x\nproperty float y\n"
                    b"property float z\nend_header\n" + np.asarray(q, "<f4").tobytes())
    (out / "report.json").write_text(json.dumps({"sfm": {"arkit_drift_m": {"median": 0.03}}, "final": [str(ply)]}))
    s2p = np.eye(4); s2p[:3, 3] = [1, 0, 2]
    (cap / "capture.json").write_text(json.dumps({"name": "Desk", "project": {"asset": "desk_1", "session_to_project": s2p.reshape(-1).tolist()}}))

    zp, res = results.build(out, cap)
    with zipfile.ZipFile(zp) as zf:
        meta = json.loads(zf.read("results.json"))
        lines = [json.loads(l) for l in zf.read("poses.jsonl").decode().splitlines() if l.strip()]
        body = zf.read("splat.ply")
    err = max(np.abs(np.asarray(l["pose"]).reshape(4, 4) - truth[l["i"]]).max() for l in lines)
    check("refined poses in the phone convention", err < 1e-9 and len(lines) == 6, "max |diff| %.2e" % err)
    check("moved/turned reported", all(0.0 < l["turned_deg"] < 5 for l in lines), str([round(l["turned_deg"], 2) for l in lines]))
    S = np.asarray(meta["splat_to_session"]).reshape(4, 4)
    qq = np.frombuffer(body[body.index(b"end_header\n") + 11:], "<f4").astype(float)
    back = (S @ np.append(qq, 1))[:3]
    check("splat point back in the session frame", np.allclose(back, p_session, atol=1e-6), str(back))
    check("session_to_project carried", np.allclose(np.asarray(meta["session_to_project"]).reshape(4, 4), s2p), "")
    check("names", meta["capture"] == "Desk" and meta["asset"] == "desk_1" and meta["splat"] == "splat.ply", str(meta["capture"]))
    print("\nPASS" if not fails else "\nFAIL: " + ", ".join(fails))
    return 1 if fails else 0


if __name__ == "__main__":
    sys.exit(main())
