#!/usr/bin/env python3
"""Results bundle for the phone: what ingest.py learned about a capture, in the phone's own conventions.

    results.py OUT_DIR CAPTURE_DIR [-o OUT_DIR/<name>_results.zip]

OUT_DIR is ingest.py's output for one capture (solve.npz, views.json, report.json, final/<name>.ply);
CAPTURE_DIR is the capture (or project asset) folder it was made from (capture.json).

The zip holds
  results.json   {"format": "strata-results", "version": 1, "capture": name, "asset": id | null,
                  "frame": "session", "splat": "splat.ply" | null,
                  "splat_to_session": 16 floats row-major (trained splat coords -> the capture's ARKit
                                      session frame, +Y up, metres; ingest trains in +Y down),
                  "session_to_project": 16 floats | null (from capture.json "project"),
                  "pose_correction": ingest's alignment stats (ARKit drift before the solve, ...),
                  "poses": "poses.jsonl", "count": n}
  poses.jsonl    one line per solved image: {"name", "group", "i", "t",
                  "pose": refined camera->world, ARKit camera axes, session frame, 16 floats row-major
                          (exactly the convention of stills/stills.jsonl and stream/frames.jsonl),
                  "arkit": the pose the phone recorded, "moved_m", "turned_deg"}
  splat.ply      the trained, filtered splat (unchanged bytes), when training ran

So on the phone: still i's corrected pose is the poses.jsonl line with group "still" and i, and a splat
point p goes to the session frame as splat_to_session * p (then session_to_project for the room).
"""
import argparse, json, math, sys, zipfile
from pathlib import Path

import numpy as np

FLIP = np.diag([1.0, -1.0, -1.0, 1.0])     # ARKit camera axes <-> OpenCV camera axes (ingest.FLIP)
WORLD = np.diag([1.0, -1.0, -1.0, 1.0])    # ARKit world (+Y up) -> ingest output world (+Y down) (ingest.WORLD)


def rot_deg(a, b):
    R = a[:3, :3].T @ b[:3, :3]
    return math.degrees(math.acos(max(-1.0, min(1.0, (np.trace(R) - 1) / 2))))


def build(out_dir, capture_dir, zip_path=None):
    out_dir, capture_dir = Path(out_dir), Path(capture_dir)
    z = np.load(out_dir / "solve.npz")
    solved = {str(n): p for n, p in zip(z["names"], z["poses"])}          # c2w, OpenCV camera, session world
    views = {v["name"]: v for v in json.loads((out_dir / "views.json").read_text())["views"]}
    report = json.loads((out_dir / "report.json").read_text()) if (out_dir / "report.json").exists() else {}
    cap = json.loads((capture_dir / "capture.json").read_text()) if (capture_dir / "capture.json").exists() else {}
    pb = cap.get("project") or {}
    s2p = pb.get("session_to_project")
    name = cap.get("name") or json.loads((out_dir / "views.json").read_text()).get("name") or out_dir.name
    lines = []
    for n in sorted(solved):
        v = views.get(n, {})
        refined = solved[n] @ FLIP                                         # back to ARKit camera axes
        ln = {"name": n, "group": v.get("group"), "t": v.get("t"), "pose": refined.reshape(-1).tolist()}
        try:
            ln["i"] = int(n.split("_")[1].split(".")[0])
        except (IndexError, ValueError):
            ln["i"] = None
        if v.get("c2w"):
            a = np.asarray(v["c2w"], float).reshape(4, 4)
            ln["arkit"] = a.reshape(-1).tolist()
            ln["moved_m"] = float(np.linalg.norm(refined[:3, 3] - a[:3, 3]))
            ln["turned_deg"] = rot_deg(a, refined)
        lines.append(ln)
    plys = [Path(p) for p in report.get("final", []) if str(p).endswith(".ply") and Path(p).exists()]
    if not plys:
        plys = sorted((out_dir / "final").glob("*.ply")) if (out_dir / "final").exists() else []
    res = {"format": "strata-results", "version": 1, "capture": name, "asset": pb.get("asset"),
           "frame": "session", "splat": "splat.ply" if plys else None,
           "splat_to_session": np.linalg.inv(WORLD).reshape(-1).tolist(),
           "session_to_project": s2p if s2p else None,
           "pose_correction": report.get("sfm"), "poses": "poses.jsonl", "count": len(lines)}
    moved = [l["moved_m"] for l in lines if "moved_m" in l]
    if moved:
        res["moved_m"] = {"median": float(np.median(moved)), "max": float(np.max(moved))}
    zip_path = Path(zip_path) if zip_path else out_dir / ("%s_results.zip" % str(name).replace("/", "_"))
    with zipfile.ZipFile(zip_path, "w", zipfile.ZIP_DEFLATED) as zf:
        zf.writestr("results.json", json.dumps(res, indent=1))
        zf.writestr("poses.jsonl", "\n".join(json.dumps(l) for l in lines) + "\n")
        if plys:
            zf.write(plys[-1], "splat.ply", compress_type=zipfile.ZIP_STORED)
    return zip_path, res


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("out_dir")
    ap.add_argument("capture_dir")
    ap.add_argument("-o", "--output")
    a = ap.parse_args(argv)
    p, res = build(a.out_dir, a.capture_dir, a.output)
    print("wrote %s (%d poses%s)" % (p, res["count"], ", splat" if res["splat"] else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
