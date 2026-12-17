//! LiDAR depth → coloured, voxel-fused points (replaces ingest.lidar_points; same maths).
//!
//! Job file (little endian):
//!   magic b"SFJ1", u32 n_views, f64 voxel, f64 max_depth, u32 min_count
//!   per view:
//!     u32 w, u32 h                      depth size
//!     f64 fx fy cx cy, u32 W, u32 H     intrinsics of the image (OpenCV model, pixels)
//!     f64[16] pose                      camera(OpenCV: x right, y down, z forward) → world, row-major
//!     f32[w*h] depth                    metres, 0 = none (confidence already applied)
//!     u32 len, u8[len] image path       JPEG; colour = INTER_AREA-like box average down to w×h
//! Output: magic b"SFP1", u64 n, then n × (f64 x, f64 y, f64 z, u8 r, u8 g, u8 b) packed (27 bytes).
//! Points: voxel means of position and colour over all samples in the voxel; voxels with fewer than
//! min_count samples are dropped (single-frame flyers).

use rayon::prelude::*;
use std::collections::HashMap;
use std::fs;
use std::hash::{BuildHasherDefault, Hasher};
use std::io::Write;

struct View {
    w: usize,
    h: usize,
    k: [f64; 4],
    big_w: usize,
    big_h: usize,
    pose: [f64; 16],
    depth: Vec<f32>,
    image: String,
}

#[derive(Default, Clone, Copy)]
struct Acc {
    p: [f64; 3],
    c: [f64; 3],
    n: u32,
}

/// FxHash: fast for integer keys.
#[derive(Default)]
struct Fx(u64);
impl Hasher for Fx {
    fn finish(&self) -> u64 {
        self.0
    }
    fn write(&mut self, bytes: &[u8]) {
        for b in bytes {
            self.write_u64(*b as u64)
        }
    }
    fn write_u64(&mut self, i: u64) {
        self.0 = (self.0.rotate_left(5) ^ i).wrapping_mul(0x51_7c_c1_b7_27_22_0a_95);
    }
    fn write_i64(&mut self, i: i64) {
        self.write_u64(i as u64)
    }
}
type Map = HashMap<[i64; 3], Acc, BuildHasherDefault<Fx>>;

struct Reader<'a> {
    b: &'a [u8],
    o: usize,
}
impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8], String> {
        if self.o + n > self.b.len() {
            return Err(format!("job truncated at byte {}", self.o));
        }
        let s = &self.b[self.o..self.o + n];
        self.o += n;
        Ok(s)
    }
    fn u32(&mut self) -> Result<u32, String> {
        Ok(u32::from_le_bytes(self.take(4)?.try_into().unwrap()))
    }
    fn f64(&mut self) -> Result<f64, String> {
        Ok(f64::from_le_bytes(self.take(8)?.try_into().unwrap()))
    }
}

fn parse(b: &[u8]) -> Result<(Vec<View>, f64, f64, u32), String> {
    let mut r = Reader { b, o: 0 };
    if r.take(4)? != b"SFJ1" {
        return Err("bad job magic".into());
    }
    let n = r.u32()? as usize;
    let voxel = r.f64()?;
    let max_depth = r.f64()?;
    let min_count = r.u32()?;
    let mut views = Vec::with_capacity(n);
    for _ in 0..n {
        let w = r.u32()? as usize;
        let h = r.u32()? as usize;
        let k = [r.f64()?, r.f64()?, r.f64()?, r.f64()?];
        let big_w = r.u32()? as usize;
        let big_h = r.u32()? as usize;
        let mut pose = [0.0; 16];
        for p in pose.iter_mut() {
            *p = r.f64()?;
        }
        let raw = r.take(w * h * 4)?;
        let depth = raw.chunks_exact(4).map(|c| f32::from_le_bytes(c.try_into().unwrap())).collect();
        let len = r.u32()? as usize;
        let image = String::from_utf8(r.take(len)?.to_vec()).map_err(|e| e.to_string())?;
        views.push(View { w, h, k, big_w, big_h, pose, depth, image });
    }
    Ok((views, voxel, max_depth, min_count))
}

/// Decode a JPEG to RGB8 (w, h, pixels).
fn decode(path: &str) -> Option<(usize, usize, Vec<u8>)> {
    let data = fs::read(path).ok()?;
    let opts = zune_jpeg::zune_core::options::DecoderOptions::default()
        .jpeg_set_out_colorspace(zune_jpeg::zune_core::colorspace::ColorSpace::RGB);
    let mut d = zune_jpeg::JpegDecoder::new_with_options(&data, opts);
    let px = d.decode().ok()?;
    let (w, h) = d.dimensions()?;
    Some((w as usize, h as usize, px))
}

/// Area weights for one axis: destination cell j covers source [j·r, (j+1)·r), r = src/dst; each source
/// pixel contributes its overlap (cv2 INTER_AREA for shrinking).
fn area_weights(src: usize, dst: usize) -> Vec<(usize, usize, f32)> {
    let r = src as f64 / dst as f64;
    let mut out = Vec::with_capacity(src + dst);
    for j in 0..dst {
        let (a, b) = (j as f64 * r, (j as f64 + 1.0) * r);
        let mut i = a.floor() as usize;
        while (i as f64) < b && i < src {
            let lo = (i as f64).max(a);
            let hi = ((i + 1) as f64).min(b);
            if hi > lo {
                out.push((i, j, ((hi - lo) / r) as f32));
            }
            i += 1;
        }
    }
    out
}

/// Area-resample RGB8 to w×h (separable: rows first, then columns).
fn area_down(src: &[u8], sw: usize, sh: usize, w: usize, h: usize) -> Vec<[f32; 3]> {
    let wx = area_weights(sw, w);
    let wy = area_weights(sh, h);
    // horizontal pass: sh rows × w
    let mut tmp = vec![[0f32; 3]; sh * w];
    for y in 0..sh {
        let row = &src[y * sw * 3..(y + 1) * sw * 3];
        let t = &mut tmp[y * w..(y + 1) * w];
        for &(i, j, k) in &wx {
            for c in 0..3 {
                t[j][c] += row[3 * i + c] as f32 * k;
            }
        }
    }
    let mut out = vec![[0f32; 3]; w * h];
    for &(i, j, k) in &wy {
        let (s, d) = (&tmp[i * w..(i + 1) * w], j * w);
        for x in 0..w {
            for c in 0..3 {
                out[d + x][c] += s[x][c] * k;
            }
        }
    }
    out
}

fn fuse_view(v: &View, voxel: f64, max_depth: f64, map: &mut Map) -> bool {
    let Some((sw, sh, px)) = decode(&v.image) else { return false };
    let small = area_down(&px, sw, sh, v.w, v.h);
    let (sx, sy) = (v.w as f64 / v.big_w as f64, v.h as f64 / v.big_h as f64);
    let [fx, fy, cx, cy] = v.k;
    let p = &v.pose;
    for vv in 0..v.h {
        for uu in 0..v.w {
            let i = vv * v.w + uu;
            let z = v.depth[i] as f64;
            if !(z > 0.1 && z < max_depth) {
                continue;
            }
            let x = ((uu as f64 + 0.5) / sx - cx) / fx * z;
            let y = ((vv as f64 + 0.5) / sy - cy) / fy * z;
            let wp = [
                p[0] * x + p[1] * y + p[2] * z + p[3],
                p[4] * x + p[5] * y + p[6] * z + p[7],
                p[8] * x + p[9] * y + p[10] * z + p[11],
            ];
            let key = [(wp[0] / voxel).floor() as i64, (wp[1] / voxel).floor() as i64, (wp[2] / voxel).floor() as i64];
            let a = map.entry(key).or_default();
            let c = small[i];
            for k in 0..3 {
                a.p[k] += wp[k];
                a.c[k] += c[k] as f64;
            }
            a.n += 1;
        }
    }
    true
}

pub fn run(job: &str, out: &str) -> Result<(), String> {
    let t0 = std::time::Instant::now();
    let bytes = fs::read(job).map_err(|e| format!("{job}: {e}"))?;
    let (views, voxel, max_depth, min_count) = parse(&bytes)?;
    drop(bytes);
    // per-thread maps over chunks of views, then merged
    let (merged, used) = views
        .par_iter()
        .fold(
            || (Map::default(), 0usize),
            |(mut m, n), v| {
                let ok = fuse_view(v, voxel, max_depth, &mut m);
                (m, n + ok as usize)
            },
        )
        .reduce(
            || (Map::default(), 0usize),
            |(mut a, na), (mut b, nb)| {
                if a.len() < b.len() {
                    std::mem::swap(&mut a, &mut b);
                }
                for (k, v) in b {
                    let e = a.entry(k).or_default();
                    for i in 0..3 {
                        e.p[i] += v.p[i];
                        e.c[i] += v.c[i];
                    }
                    e.n += v.n;
                }
                (a, na + nb)
            },
        );
    let mut buf: Vec<u8> = Vec::with_capacity(12 + merged.len() * 27);
    buf.extend_from_slice(b"SFP1");
    buf.extend_from_slice(&0u64.to_le_bytes());
    let mut n = 0u64;
    for a in merged.values() {
        if a.n < min_count {
            continue;
        }
        let k = a.n as f64;
        for i in 0..3 {
            buf.extend_from_slice(&(a.p[i] / k).to_le_bytes());
        }
        for i in 0..3 {
            buf.push((a.c[i] / k).round().clamp(0.0, 255.0) as u8);
        }
        n += 1;
    }
    buf[4..12].copy_from_slice(&n.to_le_bytes());
    let mut f = fs::File::create(out).map_err(|e| format!("{out}: {e}"))?;
    f.write_all(&buf).map_err(|e| e.to_string())?;
    eprintln!(
        "strata-fast fuse-lidar: {used}/{} views, {} voxels, {n} points kept (min {min_count}), {:.2} s",
        views.len(),
        merged.len(),
        t0.elapsed().as_secs_f64()
    );
    Ok(())
}
