"""Take quality report from stream/frames.jsonl: the same rules as the app (StrataCore Quality.swift),
so the PC prints the grade the phone showed. verify_core.py cross-checks the two."""
import json
import math
from pathlib import Path

FAST_ANG, FAST_LIN, JUMP_M = 0.72, 0.56, 0.12


def _median(xs):
    if not xs:
        return None
    s = sorted(xs)
    n = len(s)
    return s[n // 2] if n % 2 else (s[n // 2 - 1] + s[n // 2]) / 2


def report(frames_jsonl):
    r = {"frames": 0, "duration": 0.0, "fps": 0.0, "trackingNormal": 0.0, "limitedReasons": {},
         "depthFraction": 0.0, "tooFastFraction": 0.0, "pathLength": 0.0, "poseJumps": 0, "gaps": 0,
         "medianLux": None, "exposureRange": None, "grade": "?", "score": 0.0, "issues": []}
    last_t = last_p = None
    last_track = ""
    dts, lux, expo, times = [], [], [], []
    normal = depth = fast = 0
    p = Path(frames_jsonl)
    lines = p.read_bytes().split(b"\n") if p.exists() else []
    for line in lines:
        if not line.strip():
            continue
        try:
            o = json.loads(line)
            t = float(o["t"])
        except Exception:
            continue
        r["frames"] += 1
        times.append(t)
        track = o.get("track", "")
        if track == "normal":
            normal += 1
        else:
            reason = track[8:] if track.startswith("limited:") else track
            r["limitedReasons"][reason] = r["limitedReasons"].get(reason, 0) + 1
        if o.get("d") is True:
            depth += 1
        if float(o.get("ang", 0)) > FAST_ANG or float(o.get("lin", 0)) > FAST_LIN:
            fast += 1
        if "lux" in o:
            lux.append(float(o["lux"]))
        if "exp" in o and "iso" in o and o["exp"] > 0 and o["iso"] > 0:
            expo.append(float(o["exp"]) * float(o["iso"]))
        m = o.get("pose")
        if isinstance(m, list) and len(m) == 16:
            pt = (m[3], m[7], m[11])
            if last_p is not None:
                step = math.dist(pt, last_p)
                if step > JUMP_M and track == "normal" and last_track == "normal":
                    r["poseJumps"] += 1
                else:
                    r["pathLength"] += step
            last_p = pt
        if last_t is not None:
            dts.append(t - last_t)
        last_t = t
        last_track = track
    if r["frames"] <= 1:
        r["grade"] = "F"
        r["issues"] = [{"severity": 2, "text": "No frames recorded"}]
        return r
    r["duration"] = times[-1] - times[0]
    med = _median(dts) or 1 / 30
    r["fps"] = 1 / med if med > 0 else 0
    r["gaps"] = sum(1 for d in dts if d > med * 2.5)
    n = r["frames"]
    r["trackingNormal"] = normal / n
    r["depthFraction"] = depth / n
    r["tooFastFraction"] = fast / n
    r["medianLux"] = _median(lux)
    if expo and min(expo) > 0:
        r["exposureRange"] = max(expo) / min(expo)
    score = 100.0
    issues = r["issues"]

    def add(sev, text, cost):
        nonlocal score
        issues.append({"severity": sev, "text": text})
        score -= cost

    if r["trackingNormal"] < 0.8:
        top = max(r["limitedReasons"].items(), key=lambda kv: kv[1])[0] if r["limitedReasons"] else "unknown"
        add(2, "Tracking limited %.0f%% of the time (mostly %s)" % ((1 - r["trackingNormal"]) * 100, top), 35)
    elif r["trackingNormal"] < 0.95:
        add(1, "Tracking limited %.0f%% of the time" % ((1 - r["trackingNormal"]) * 100), 10)
    if r["depthFraction"] < 0.5:
        add(2, "LiDAR depth on only %.0f%% of frames" % (r["depthFraction"] * 100), 25)
    if r["tooFastFraction"] > 0.15:
        add(2, "Moving too fast %.0f%% of the time: expect blur" % (r["tooFastFraction"] * 100), 20)
    elif r["tooFastFraction"] > 0.05:
        add(1, "Some fast motion (%.0f%% of frames)" % (r["tooFastFraction"] * 100), 7)
    if r["poseJumps"] > 0:
        j = r["poseJumps"]
        add(2 if j > 3 else 1, "%d sudden pose jump%s (tracking snapped); the PC re-solve should fix them" % (j, "" if j == 1 else "s"), min(20, j * 4))
    if r["gaps"] > max(3, n // 100):
        add(1, "%d gaps in the frame stream (dropped frames)" % r["gaps"], 8)
    if r["medianLux"] is not None and r["medianLux"] < 60:
        add(1, "Dim (about %.0f lux): turn on lights for sharper frames" % r["medianLux"], 10)
    if r["exposureRange"] is not None and r["exposureRange"] > 4:
        add(0, "Exposure varied %.1f×; lock exposure for consistent colour" % r["exposureRange"], 3)
    if r["duration"] < 8:
        add(1, "Very short take (%.0f s)" % r["duration"], 10)
    r["score"] = max(0.0, min(100.0, score))
    r["grade"] = "A" if r["score"] >= 85 else "B" if r["score"] >= 70 else "C" if r["score"] >= 50 else "D"
    if not issues:
        issues.append({"severity": 0, "text": "Clean take"})
    return r


def summary(r):
    return "quality %s (%.0f): %s" % (r["grade"], r["score"], "; ".join(i["text"] for i in r["issues"]))
