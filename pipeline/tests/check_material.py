#!/usr/bin/env python3
"""Run material.py on a synthetic asset from make_material_synthetic.py and score it against truth.

    check_material.py ASSET_DIR OUT_DIR [--texel-mm 0.5] [--skip-run]

Reports (on the untiled maps, central 80 % of the sample, after a sub-texel registration to truth):
* albedo: best single global scale, then median / mean relative RGB error and chromaticity error
* roughness MAE per region (u < 0: 0.3, u >= 0: 0.7), excluding 1 cm around the boundary
* normal angular error (median, p90)
* registration offset and scale vs truth, and the tile's physical size
For a --grain asset it also checks that the grain (and the 2 mm joints) run along texture X in the
written maps, that the tile height is a whole number of joint periods, and that normal.png's x/y
were remapped with the pixels. For a --no-torch asset it checks the ambient fallback.
"""
import argparse, json, math, sys, time
from pathlib import Path
import numpy as np
import cv2

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import material  # noqa: E402

LUMA = np.array([0.2126, 0.7152, 0.0722])


def area(img, n):
    return cv2.resize(img.astype(np.float32), (n, n), interpolation=cv2.INTER_AREA)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("asset")
    ap.add_argument("out")
    ap.add_argument("--texel-mm", type=float, default=0.5)
    ap.add_argument("--skip-run", action="store_true", help="score an existing OUT")
    a = ap.parse_args()
    asset, out = Path(a.asset), Path(a.out)
    truth = np.load(asset / "truth.npz")
    tj = json.loads((asset / "truth.json").read_text())
    mj = json.loads((asset / "material.json").read_text())
    t0 = time.time()
    if a.skip_run:
        res = json.loads((out / "material/material_out.json").read_text())
    else:
        res = material.process(asset, out, texel_mm=a.texel_mm, debug=True)
    runtime = time.time() - t0
    fm = np.load(out / "material/full_maps.npz")
    N = fm["albedo"].shape[0]
    ta = area(truth["albedo"], N)
    tr = area(truth["roughness"], N)
    tn = area(truth["normal"], N)
    tn /= np.linalg.norm(tn, axis=-1, keepdims=True)
    ea = fm["albedo"].astype(np.float64)

    # registration of the estimate to truth (ECC affine on luminance): offset + scale
    tl, el = (ta @ LUMA).astype(np.float32), (ea @ LUMA).astype(np.float32)
    w = np.eye(2, 3, dtype=np.float32)
    try:
        _, w = cv2.findTransformECC(tl / tl.mean(), el / el.mean(), w, cv2.MOTION_AFFINE,
                                    (cv2.TERM_CRITERIA_COUNT | cv2.TERM_CRITERIA_EPS, 200, 1e-7), None, 5)
    except cv2.error:
        pass
    scale = math.sqrt(abs(np.linalg.det(w[:, :2])))
    c = np.array([(N - 1) / 2, (N - 1) / 2])
    offset_mm = float(np.linalg.norm(w[:, :2] @ c + w[:, 2] - c) * a.texel_mm)
    fl = cv2.INTER_LINEAR | cv2.WARP_INVERSE_MAP
    reg = lambda m: cv2.warpAffine(m.astype(np.float32), w, (N, N), flags=fl, borderMode=cv2.BORDER_REPLICATE)  # noqa
    ea = reg(ea)
    m0 = int(0.1 * N)
    S = slice(m0, N - m0)
    report = {"mode": res["mode"], "runtime_s": round(runtime, 1), "views_used": res.get("views_used"),
              "registration": {"offset_mm": round(offset_mm, 2), "scale_err_pct": round((scale - 1) * 100, 3)},
              "size_m": res["size_m"], "tile_px": res["tile_px"], "texel_mm": res["texel_mm"]}

    A, T = ea[S, S], ta[S, S].astype(np.float64)
    k = float((A * T).sum() / (A * A).sum())
    rel = np.abs(k * A - T).sum(-1) / T.sum(-1)
    chA, chT = A / A.sum(-1, keepdims=True), T / T.sum(-1, keepdims=True)
    chroma = np.abs(chA - chT).sum(-1) / np.abs(chT).sum(-1)
    report["albedo"] = {"global_scale_to_truth": round(k, 4), "rel_err_median": round(float(np.median(rel)), 4),
                        "rel_err_mean": round(float(rel.mean()), 4), "chroma_err_median": round(float(np.median(chroma)), 4)}

    if res["mode"] == "flash":
        er = reg(fm["roughness"])
        cols = np.arange(N)[None, :].repeat(N, 0)
        rows_ok = np.zeros((N, N), bool)
        rows_ok[S, S] = True
        band = int(round(10 / a.texel_mm))
        left = rows_ok & (cols < N // 2 - band)
        right = rows_ok & (cols >= N // 2 + band)
        report["roughness"] = {
            "mae_0.3_region": round(float(np.abs(er - tr)[left].mean()), 4),
            "mae_0.7_region": round(float(np.abs(er - tr)[right].mean()), 4),
            "median_0.3_region": round(float(np.median(er[left])), 3),
            "median_0.7_region": round(float(np.median(er[right])), 3),
            "mae_all_incl_boundary": round(float(np.abs(er - tr)[rows_ok].mean()), 4)}
        p, q = reg(fm["p"]), reg(fm["q"])
        en = np.stack([p, q, np.ones_like(p)], -1)
        en /= np.linalg.norm(en, axis=-1, keepdims=True)
        ang = np.degrees(np.arccos(np.clip((en * tn).sum(-1), -1, 1)))[S, S]
        tilted = np.degrees(np.arccos(np.clip(tn[..., 2], -1, 1)))[S, S] > 5
        report["normal_deg"] = {"median": round(float(np.median(ang)), 2), "p90": round(float(np.percentile(ang, 90)), 2),
                                "median_on_bumps(>5deg)": round(float(np.median(ang[tilted])), 2) if tilted.any() else None}
        report["torch"] = {"I0": res["torch_I0"], "I0_truth": tj["I0"], "falloff_a": res["torch_falloff"]["a"],
                           "falloff_truth": tj["falloff_a"]}

    if abs(res.get("grain_angle_deg", 0)) < 0.5:
        report["height"] = height_check(out / "material", res, truth, N)
    report["grain"] = {k2: res.get(k2) for k2 in ("grain_axis_used", "grain_source", "coherence", "grain_estimated_deg")}
    if tj.get("grain", "none") != "none":
        report["grain_check"] = grain_check(out / "material", res, truth, N, mj, a.texel_mm)
    print(json.dumps(report, indent=1))
    (out / "check_report.json").write_text(json.dumps(report, indent=1))


def height_check(d, res, truth, N):
    """height.png (decoded with the JSON range) vs truth height over the un-blended tile interior,
    both with mean and best-fit plane removed."""
    hp = cv2.imread(str(d / "height.png"), cv2.IMREAD_UNCHANGED).astype(np.float64) / 65535
    hm = res["height_min_m"] + hp * (res["height_max_m"] - res["height_min_m"])
    th = area(truth["height"].astype(np.float32), N).astype(np.float64)
    lay = res["tile_layout"]
    ovx, ovy = lay["overlap"]
    r0, c0 = lay["row0"], lay["col0"]
    e = hm[ovy:lay["h"], ovx:lay["w"]]
    t = th[r0 + ovy:r0 + lay["h"], c0 + ovx:c0 + lay["w"]]

    def deplane(z):
        yy, xx = np.mgrid[:z.shape[0], :z.shape[1]]
        A = np.c_[xx.ravel(), yy.ravel(), np.ones(z.size)]
        return z - (A @ np.linalg.lstsq(A, z.ravel(), rcond=None)[0]).reshape(z.shape)
    e, t = deplane(e), deplane(t)
    return {"correlation": round(float((e * t).sum() / math.sqrt((e * e).sum() * (t * t).sum())), 3),
            "amplitude_ratio": round(float(e.std() / t.std()), 3),
            "truth_range_mm": round(float(t.max() - t.min()) * 1000, 3)}


def grain_check(d, res, truth, N, mj, texel_mm):
    alb = cv2.imread(str(d / "albedo.png"))[..., ::-1].astype(np.float32) / 255
    lum = np.log(np.maximum(alb @ LUMA, 1e-3)).astype(np.float32)
    gx = cv2.Sobel(lum, cv2.CV_32F, 1, 0)
    gy = cv2.Sobel(lum, cv2.CV_32F, 0, 1)
    along_x = float((gy * gy).sum() / (gx * gx).sum())        # >1: variation across rows = grain along X
    out = {"grain_axis_in_material_json": mj.get("grain_axis"), "gradient_energy_y_over_x": round(along_x, 2),
           "grain_along_x": along_x > 2}
    # joints: dark rows, regular, continuing across the vertical wrap
    prof = np.median(alb @ LUMA, axis=1)
    twice = np.concatenate([prof, prof])
    dips = [i for i in range(1, len(twice) - 1) if twice[i] < 0.5 * np.median(twice)
            and twice[i] <= twice[i - 1] and twice[i] < twice[i + 1]]
    merged = []
    for i in dips:
        if not merged or i - merged[-1] > 5:
            merged.append(i)
    gaps = np.diff(merged) * texel_mm if len(merged) > 1 else np.array([])
    th = res["tile_px"][1]
    per_px = 75.0 / texel_mm
    out.update({"joint_rows_in_two_tiles": len(merged), "joint_spacing_mm": [round(float(g), 1) for g in gaps],
                "tile_h_px": th, "tile_h_over_period": round(th / per_px, 3),
                "seams_reported": res["tile_layout"]["seams"]})
    # normal x/y remap: written normal.png vs truth turned 90 deg clockwise with x' = ny, y' = -nx
    nimg = cv2.imread(str(d / "normal.png"), cv2.IMREAD_UNCHANGED)[..., ::-1].astype(np.float64) / 65535 * 2 - 1
    tn = area(truth["normal"], N)
    rot = np.rot90(tn, -1)
    exp = np.stack([rot[..., 1], -rot[..., 0], rot[..., 2]], -1)
    wrong = np.stack([rot[..., 0], rot[..., 1], rot[..., 2]], -1)          # pixels turned, x/y not remapped
    lay = res["tile_layout"]
    ovx, ovy = lay["overlap"]
    r0, c0 = lay["row0"], lay["col0"]
    sub = nimg[ovy:lay["h"], ovx:lay["w"]]
    E = exp[r0 + ovy:r0 + lay["h"], c0 + ovx:c0 + lay["w"]]
    Wr = wrong[r0 + ovy:r0 + lay["h"], c0 + ovx:c0 + lay["w"]]
    tilted = np.degrees(np.arccos(np.clip(E[..., 2] / np.linalg.norm(E, axis=-1), -1, 1))) > 8

    def angerr(X, Y):
        X = X / np.linalg.norm(X, axis=-1, keepdims=True)
        Y = Y / np.linalg.norm(Y, axis=-1, keepdims=True)
        return np.degrees(np.arccos(np.clip((X * Y).sum(-1), -1, 1)))
    out["normal_png_vs_turned_truth_deg_median_on_bumps"] = round(float(np.median(angerr(sub, E)[tilted])), 2)
    out["same_if_xy_not_remapped_deg"] = round(float(np.median(angerr(sub, Wr)[tilted])), 2)
    return out


if __name__ == "__main__":
    main()
