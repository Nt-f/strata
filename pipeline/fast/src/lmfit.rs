//! Per-texel Levenberg–Marquardt material fit (port of material.py lm_fit / residual / bases /
//! solve_linear). Each texel is independent, so texels run in parallel with rayon.
//!
//! Model per texel t, view k, channel c:  Y ≈ kd_c·Dk + ks_c·Sk, with Dk, Sk from a GGX/Smith
//! shading of the tangent-space light/view/half vectors and the texel's (p, q, roughness).

use rayon::prelude::*;

const LO: [f32; 3] = [-1.5, -1.5, 0.04];
const HI: [f32; 3] = [1.5, 1.5, 1.0];
const PI: f32 = std::f32::consts::PI;

pub struct Geo<'a> {
    pub k: usize,
    pub lt: &'a [f32], // K*3
    pub vt: &'a [f32],
    pub ht: &'a [f32],
    pub ir2: &'a [f32], // K
    pub th2: &'a [f32],
}

/// Diffuse and specular bases for all views of one texel.
fn bases(th: [f32; 3], g: &Geo, a: f32, dk: &mut [f32], sk: &mut [f32]) {
    let (p, q, rho) = (th[0], th[1], th[2]);
    let nz = 1.0 / (1.0 + p * p + q * q).sqrt();
    let al = rho * rho;
    let a2 = al * al;
    for k in 0..g.k {
        let l = &g.lt[3 * k..3 * k + 3];
        let v = &g.vt[3 * k..3 * k + 3];
        let h = &g.ht[3 * k..3 * k + 3];
        let nl0 = (p * l[0] + q * l[1] + l[2]) * nz;
        let nv = ((p * v[0] + q * v[1] + v[2]) * nz).clamp(1e-3, 1.0);
        let nh = ((p * h[0] + q * h[1] + h[2]) * nz).clamp(0.0, 1.0);
        let gg = g.ir2[k] * (1.0 + a * g.th2[k]);
        if nl0 > 1e-3 {
            let nl = nl0.min(1.0);
            let den = nh * nh * (a2 - 1.0) + 1.0;
            let d = a2 / (PI * den * den);
            let g1l = 2.0 * nl / (nl + (a2 + (1.0 - a2) * nl * nl).sqrt());
            let g1v = 2.0 * nv / (nv + (a2 + (1.0 - a2) * nv * nv).sqrt());
            dk[k] = gg * nl;
            sk[k] = gg * d * g1l * g1v / (4.0 * nv);
        } else {
            dk[k] = 0.0;
            sk[k] = 0.0;
        }
    }
}

/// Closed-form albedo (and RGB specular when `ks` is None).
fn solve_linear(dk: &[f32], sk: &[f32], y: &[f32], w: &[f32], ks: Option<f32>) -> ([f32; 3], [f32; 3]) {
    let kn = dk.len();
    let mut kd = [0f32; 3];
    let mut ksr = [0f32; 3];
    for c in 0..3 {
        if let Some(ks) = ks {
            let (mut num, mut den) = (0f64, 0f64);
            for k in 0..kn {
                let (wv, d) = (w[3 * k + c] as f64, dk[k] as f64);
                num += wv * d * (y[3 * k + c] as f64 - ks as f64 * sk[k] as f64);
                den += wv * d * d;
            }
            kd[c] = ((num / den.max(1e-20)) as f32).max(0.0);
            ksr[c] = ks;
        } else {
            let (mut a, mut b, mut cc, mut y1, mut y2) = (0f64, 0f64, 0f64, 0f64, 0f64);
            for k in 0..kn {
                let (wv, d, s, yy) = (w[3 * k + c] as f64, dk[k] as f64, sk[k] as f64, y[3 * k + c] as f64);
                a += wv * d * d;
                b += wv * d * s;
                cc += wv * s * s;
                y1 += wv * d * yy;
                y2 += wv * s * yy;
            }
            let det = a * cc - b * b;
            let ok = det > 1e-6 * (a * cc).max(1e-30);
            let (mut kdv, mut ksv) = if ok { ((cc * y1 - b * y2) / det, (a * y2 - b * y1) / det) } else { (y1 / a.max(1e-20), 0.0) };
            if ksv < 0.0 {
                kdv = y1 / a.max(1e-20);
                ksv = 0.0;
            }
            kd[c] = (kdv as f32).max(0.0);
            ksr[c] = ksv as f32;
        }
    }
    (kd, ksr)
}

struct Scratch {
    dk: Vec<f32>,
    sk: Vec<f32>,
}

fn residual(th: [f32; 3], g: &Geo, y: &[f32], w: &[f32], a: f32, ks: Option<f32>, s: &mut Scratch, e: &mut [f32]) -> ([f32; 3], [f32; 3]) {
    bases(th, g, a, &mut s.dk, &mut s.sk);
    let (kd, ksr) = solve_linear(&s.dk, &s.sk, y, w, ks);
    for k in 0..g.k {
        for c in 0..3 {
            e[3 * k + c] = y[3 * k + c] - kd[c] * s.dk[k] - ksr[c] * s.sk[k];
        }
    }
    (kd, ksr)
}

pub struct Out {
    pub theta: [f32; 3],
    pub kd: [f32; 3],
    pub ks: [f32; 3],
    pub info: f32,
}

/// One texel. `e_out` (K*3) receives the final residual.
#[allow(clippy::too_many_arguments)]
pub fn fit_texel(theta0: [f32; 3], prior: [f32; 3], pw: [f32; 3], g: &Geo, y: &[f32], v: &[f32], a: f32, ks: Option<f32>,
                 sigma: f32, iters: usize, e_out: &mut [f32]) -> Out {
    let kn = g.k;
    let mut s = Scratch { dk: vec![0.0; kn], sk: vec![0.0; kn] };
    let mut e0 = vec![0f32; kn * 3];
    let mut ej = vec![0f32; kn * 3];
    let mut j = vec![0f32; kn * 3 * 3]; // [kc][i]
    let mut wt = vec![0f32; kn * 3];
    let p = [sigma * sigma * pw[0], sigma * sigma * pw[1], sigma * sigma * pw[2]];
    let mut theta = theta0;
    let mut mu = 1e-2f32;
    let h = 1e-3f32;
    let mut info = 0f32;
    let prior_cost = |t: &[f32; 3]| -> f64 { (0..3).map(|i| (p[i] * (t[i] - prior[i]) * (t[i] - prior[i])) as f64).sum() };
    for _ in 0..iters {
        residual(theta, g, y, v, a, ks, &mut s, &mut e0);
        let mut cost0 = prior_cost(&theta);
        for i in 0..kn * 3 {
            let ae = e0[i].abs().max(1e-12);
            wt[i] = v[i] * (2.0 * sigma / ae).min(1.0);
            cost0 += (wt[i] * e0[i] * e0[i]) as f64;
        }
        for jj in 0..3 {
            let mut th = theta;
            th[jj] += h;
            residual(th, g, y, v, a, ks, &mut s, &mut ej);
            for i in 0..kn * 3 {
                j[3 * i + jj] = (e0[i] - ej[i]) / h;
            }
        }
        let mut am = [[0f64; 3]; 3];
        let mut b = [0f64; 3];
        let mut inf = 0f64;
        for i in 0..kn * 3 {
            let w = wt[i] as f64;
            let ji = [j[3 * i] as f64, j[3 * i + 1] as f64, j[3 * i + 2] as f64];
            for r in 0..3 {
                for c in 0..3 {
                    am[r][c] += w * ji[r] * ji[c];
                }
                b[r] += w * ji[r] * e0[i] as f64;
            }
            inf += w * ji[2] * ji[2];
        }
        info = (inf / (sigma as f64 * sigma as f64)) as f32;
        for r in 0..3 {
            am[r][r] += p[r] as f64;
            b[r] -= (p[r] * (theta[r] - prior[r])) as f64;
        }
        let mut al = am;
        for r in 0..3 {
            al[r][r] += mu as f64 * am[r][r] + 1e-12;
        }
        let Some(step) = solve3(al, b) else {
            mu *= 4.0;
            continue;
        };
        let mut new = theta;
        for r in 0..3 {
            new[r] = (theta[r] + step[r] as f32).clamp(LO[r], HI[r]);
        }
        residual(new, g, y, v, a, ks, &mut s, &mut ej);
        let mut cost1 = prior_cost(&new);
        for i in 0..kn * 3 {
            cost1 += (wt[i] * ej[i] * ej[i]) as f64;
        }
        if cost1 < cost0 {
            theta = new;
            mu /= 3.0;
        } else {
            mu *= 4.0;
        }
    }
    let (kd, ksr) = residual(theta, g, y, v, a, ks, &mut s, e_out);
    Out { theta, kd, ks: ksr, info }
}

/// 3×3 solve (Gaussian elimination with partial pivoting).
fn solve3(mut a: [[f64; 3]; 3], mut b: [f64; 3]) -> Option<[f64; 3]> {
    for c in 0..3 {
        let piv = (c..3).max_by(|&x, &y| a[x][c].abs().partial_cmp(&a[y][c].abs()).unwrap())?;
        if a[piv][c].abs() < 1e-300 {
            return None;
        }
        a.swap(c, piv);
        b.swap(c, piv);
        for r in c + 1..3 {
            let f = a[r][c] / a[c][c];
            for k in c..3 {
                a[r][k] -= f * a[c][k];
            }
            b[r] -= f * b[c];
        }
    }
    let mut x = [0f64; 3];
    for r in (0..3).rev() {
        let s: f64 = (r + 1..3).map(|k| a[r][k] * x[k]).sum();
        x[r] = (b[r] - s) / a[r][r];
    }
    Some(x)
}

/// C ABI for ctypes. Arrays are C-contiguous float32:
/// theta/prior (T,3); pw (3); lt/vt/ht (T,K,3); ir2/th2 (T,K); y/v (T,K,3); ks = NaN means "free RGB specular".
/// Outputs: theta_out/kd_out/ks_out (T,3), e_out (T,K,3), info_out (T). Returns 0 on success.
#[no_mangle]
#[allow(clippy::too_many_arguments)]
pub unsafe extern "C" fn sf_lm_fit(
    t: usize, k: usize, theta: *const f32, prior: *const f32, pw: *const f32,
    lt: *const f32, vt: *const f32, ht: *const f32, ir2: *const f32, th2: *const f32,
    y: *const f32, v: *const f32, a: f32, ks: f32, sigma: f32, iters: i32,
    theta_out: *mut f32, kd_out: *mut f32, ks_out: *mut f32, e_out: *mut f32, info_out: *mut f32,
) -> i32 {
    if t == 0 {
        return 0;
    }
    let sl = |p: *const f32, n: usize| std::slice::from_raw_parts(p, n);
    let (theta, prior, pw) = (sl(theta, t * 3), sl(prior, t * 3), sl(pw, 3));
    let (lt, vt, ht) = (sl(lt, t * k * 3), sl(vt, t * k * 3), sl(ht, t * k * 3));
    let (ir2, th2) = (sl(ir2, t * k), sl(th2, t * k));
    let (y, v) = (sl(y, t * k * 3), sl(v, t * k * 3));
    let e = std::slice::from_raw_parts_mut(e_out, t * k * 3);
    let ks = if ks.is_nan() { None } else { Some(ks) };
    let pw = [pw[0], pw[1], pw[2]];
    let outs: Vec<Out> = e
        .par_chunks_mut(k * 3)
        .enumerate()
        .map(|(i, ei)| {
            let g = Geo {
                k,
                lt: &lt[i * k * 3..(i + 1) * k * 3],
                vt: &vt[i * k * 3..(i + 1) * k * 3],
                ht: &ht[i * k * 3..(i + 1) * k * 3],
                ir2: &ir2[i * k..(i + 1) * k],
                th2: &th2[i * k..(i + 1) * k],
            };
            let th0 = [theta[3 * i], theta[3 * i + 1], theta[3 * i + 2]];
            let pr = [prior[3 * i], prior[3 * i + 1], prior[3 * i + 2]];
            fit_texel(th0, pr, pw, &g, &y[i * k * 3..(i + 1) * k * 3], &v[i * k * 3..(i + 1) * k * 3], a, ks, sigma, iters.max(0) as usize, ei)
        })
        .collect();
    let (to, ko, so, io) = (
        std::slice::from_raw_parts_mut(theta_out, t * 3),
        std::slice::from_raw_parts_mut(kd_out, t * 3),
        std::slice::from_raw_parts_mut(ks_out, t * 3),
        std::slice::from_raw_parts_mut(info_out, t),
    );
    for (i, o) in outs.iter().enumerate() {
        to[3 * i..3 * i + 3].copy_from_slice(&o.theta);
        ko[3 * i..3 * i + 3].copy_from_slice(&o.kd);
        so[3 * i..3 * i + 3].copy_from_slice(&o.ks);
        io[i] = o.info;
    }
    0
}
