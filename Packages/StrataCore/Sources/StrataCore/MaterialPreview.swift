import Foundation

/// Quick on-device material preview (the PC's material.py does the real fit).
///
/// 1. Project the sample square into chosen stream frames (ARKit camera: looks down −Z, +Y up;
///    image +y down) and rectify each view to an N×N texture (the app does the warp).
/// 2. Per texel across views: albedo = median (robust to highlights), specularity = how much brighter
///    the top views get than the median → roughness proxy, normal from the albedo's luminance gradient.
public enum MaterialPreview {
    public struct Plane: Sendable {
        public var origin: Vec3, normal: Vec3, u: Vec3, size: Double
        public init(origin: Vec3, normal: Vec3, u: Vec3, size: Double) { self.origin = origin; self.normal = normal; self.u = u; self.size = size }
        public var v: Vec3 { normal.cross(u) }
        /// Corners in texture order: (0,0) top-left = −u +v, then +u +v, +u −v, −u −v.
        public var corners: [Vec3] {
            let h = size / 2
            return [origin - u * h + v * h, origin + u * h + v * h, origin + u * h - v * h, origin - u * h - v * h]
        }
    }

    /// Pixel position of a world point; pose = camera→world (row-major 4×4), K = fx fy cx cy.
    public static func project(_ p: Vec3, pose: [Double], K: [Double]) -> (x: Double, y: Double)? {
        guard pose.count == 16, K.count >= 4 else { return nil }
        let t = Vec3(pose[3], pose[7], pose[11])
        let d = p - t
        // R^T d (columns of R are the camera axes in world)
        let xc = pose[0] * d.x + pose[4] * d.y + pose[8] * d.z
        let yc = pose[1] * d.x + pose[5] * d.y + pose[9] * d.z
        let zc = pose[2] * d.x + pose[6] * d.y + pose[10] * d.z
        guard zc < -0.02 else { return nil }                    // in front of the camera
        return (K[0] * xc / -zc + K[2], K[1] * -yc / -zc + K[3])
    }

    /// Image corners of the square, or nil when any corner is behind the camera or outside the image (with margin).
    public static func imageCorners(_ plane: Plane, pose: [Double], K: [Double], w: Int, h: Int, margin: Double = 4) -> [(x: Double, y: Double)]? {
        var out: [(x: Double, y: Double)] = []
        for c in plane.corners {
            guard let q = project(c, pose: pose, K: K),
                  q.x >= margin, q.y >= margin, q.x <= Double(w) - margin, q.y <= Double(h) - margin else { return nil }
            out.append(q)
        }
        return out
    }

    /// Viewing bin (same layout as the app's MaterialTool: 0 = overhead < 25°, 1…8 = 45° sectors at 25–65°).
    public static func bin(_ plane: Plane, camera c: Vec3) -> Int? {
        let d = c - plane.origin
        let dist = d.length
        guard dist > 1e-6 else { return nil }
        let tilt = acos(max(-1, min(1, d.dot(plane.normal) / dist))) * 180 / .pi
        var az = atan2(d.dot(plane.v), d.dot(plane.u)) * 180 / .pi
        if az < 0 { az += 360 }
        if tilt < 25 { return 0 }
        if tilt < 65 { return 1 + min(7, Int(az / 45)) }
        return nil
    }

    public struct Candidate: Sendable { public var index: Int; public var bin: Int; public var sharpness: Double
        public init(index: Int, bin: Int, sharpness: Double) { self.index = index; self.bin = bin; self.sharpness = sharpness } }

    /// Up to `perBin` frames per viewing bin, sharpest first (sharpness = −blur or any "higher is better").
    public static func select(_ c: [Candidate], perBin: Int = 4, maxTotal: Int = 36) -> [Int] {
        var byBin: [Int: [Candidate]] = [:]
        for x in c { byBin[x.bin, default: []].append(x) }
        var out: [Int] = []
        for b in byBin.keys.sorted() {
            // spread over time within the bin: split into perBin chunks, take the sharpest of each
            let xs = byBin[b]!.sorted { $0.index < $1.index }
            let k = min(perBin, xs.count)
            for j in 0..<k {
                let lo = j * xs.count / k, hi = (j + 1) * xs.count / k
                if let best = xs[lo..<hi].max(by: { $0.sharpness < $1.sharpness }) { out.append(best.index) }
            }
        }
        return Array(out.sorted().prefix(maxTotal))
    }

    public struct Maps: Sendable {
        public var n: Int
        public var albedo: [Float]       // n·n·3, linear 0…1
        public var roughness: [Float]    // n·n
        public var normal: [Float]       // n·n·3, tangent space, +z out of the surface, encoded 0…1
        public var views: Int
        /// Median |shift| (texels) applied to line the views up; large values mean the ARKit poses drifted.
        public var alignShift: Double = 0
        /// The single sharpest view (aligned, exposure-matched) and a normal map from it: detail the
        /// median of many views softens. Same layout as albedo / normal.
        public var sharpAlbedo: [Float] = []
        public var sharpNormal: [Float] = []
    }

    // MARK: view alignment
    //
    // ARKit poses drift by a centimetre or more during a sweep, so the rectified views of the same
    // square don't line up texel for texel; a straight median then smears the pattern (planks, grout)
    // and turns every edge into a fake "highlight" in the roughness. Each view is shifted (whole
    // texels, coarse-to-fine, normalised cross-correlation of high-passed luminance) onto the
    // median of all views, twice.

    /// Luminance of an RGB map.
    static func luminance(_ v: [Float], n: Int) -> [Float] {
        var l = [Float](repeating: 0, count: n * n)
        for i in 0..<(n * n) { l[i] = 0.2126 * v[3 * i] + 0.7152 * v[3 * i + 1] + 0.0722 * v[3 * i + 2] }
        return l
    }

    /// Separable box blur (radius r, edges clamped), w×h single channel.
    static func boxBlur(_ a: [Float], w: Int, h: Int, r: Int) -> [Float] {
        guard r > 0 else { return a }
        var tmp = [Float](repeating: 0, count: w * h), out = tmp
        let norm = 1 / Float(2 * r + 1)
        for y in 0..<h {
            for x in 0..<w {
                var s: Float = 0
                for k in -r...r { s += a[y * w + min(w - 1, max(0, x + k))] }
                tmp[y * w + x] = s * norm
            }
        }
        for y in 0..<h {
            for x in 0..<w {
                var s: Float = 0
                for k in -r...r { s += tmp[min(h - 1, max(0, y + k)) * w + x] }
                out[y * w + x] = s * norm
            }
        }
        return out
    }

    /// Detail only: image minus its blur (removes shading and exposure differences).
    static func highPass(_ a: [Float], w: Int, r: Int) -> [Float] {
        let b = boxBlur(a, w: w, h: w, r: r)
        return zip(a, b).map { $0 - $1 }
    }

    /// Averages f×f blocks.
    static func downsample(_ a: [Float], n: Int, f: Int) -> [Float] {
        let m = n / f
        var out = [Float](repeating: 0, count: m * m)
        let k = 1 / Float(f * f)
        for y in 0..<m {
            for x in 0..<m {
                var s: Float = 0
                for j in 0..<f { for i in 0..<f { s += a[(y * f + j) * n + x * f + i] } }
                out[y * m + x] = s * k
            }
        }
        return out
    }

    /// Normalised cross-correlation of ref(x, y) with img(x + dx, y + dy) over their overlap.
    static func ncc(_ ref: [Float], _ img: [Float], m: Int, dx: Int, dy: Int) -> Float {
        let x0 = max(0, -dx), x1 = min(m, m - dx), y0 = max(0, -dy), y1 = min(m, m - dy)
        guard x1 - x0 > m / 2, y1 - y0 > m / 2 else { return -1 }
        var ab: Float = 0, aa: Float = 0, bb: Float = 0
        ref.withUnsafeBufferPointer { r in
            img.withUnsafeBufferPointer { g in
                for y in y0..<y1 {
                    let ro = y * m, go = (y + dy) * m + dx
                    for x in x0..<x1 {
                        let a = r[ro + x], b = g[go + x]
                        ab += a * b; aa += a * a; bb += b * b
                    }
                }
            }
        }
        return ab / max(1e-12, (aa * bb).squareRoot())
    }

    /// Best integer shift of `img` onto `ref` within ±range around (cx, cy).
    static func bestShift(_ ref: [Float], _ img: [Float], m: Int, cx: Int, cy: Int, range: Int) -> (Int, Int) {
        var best = (cx, cy), score: Float = -2
        for dy in (cy - range)...(cy + range) {
            for dx in (cx - range)...(cx + range) {
                // a tiny preference for small shifts breaks ties on repeating patterns (tiles, herringbone)
                let s = ncc(ref, img, m: m, dx: dx, dy: dy) - 0.002 * Float(abs(dx) + abs(dy))
                if s > score { score = s; best = (dx, dy) }
            }
        }
        return best
    }

    /// Shift of view luminance `l` onto reference luminance `ref` (both n×n), coarse to fine.
    static func shift(of l: [Float], onto ref: [Float], n: Int, maxShift: Int) -> (dx: Int, dy: Int) {
        var levels: [Int] = []
        var f = 1
        while n / f >= 64, f <= 8 { levels.append(f); f *= 2 }
        levels.reverse()                                   // coarsest first
        var cur = (0, 0)
        var first = true
        for f in levels {
            let m = n / f
            let r = downsample(ref, n: n, f: f), g = downsample(l, n: n, f: f)
            let hr = highPass(r, w: m, r: 3), hg = highPass(g, w: m, r: 3)
            let range = first ? max(1, maxShift / f) : 2
            cur = bestShift(hr, hg, m: m, cx: cur.0, cy: cur.1, range: range)
            first = false
            if f > 1 { cur = (cur.0 * 2, cur.1 * 2) }
        }
        return cur
    }

    /// Moves an RGB map by (dx, dy): out(x, y) = v(x + dx, y + dy), edges clamped.
    static func shifted(_ v: [Float], n: Int, dx: Int, dy: Int) -> [Float] {
        guard dx != 0 || dy != 0 else { return v }
        var out = [Float](repeating: 0, count: v.count)
        for y in 0..<n {
            let sy = min(n - 1, max(0, y + dy))
            for x in 0..<n {
                let s = 3 * (sy * n + min(n - 1, max(0, x + dx))), t = 3 * (y * n + x)
                out[t] = v[s]; out[t + 1] = v[s + 1]; out[t + 2] = v[s + 2]
            }
        }
        return out
    }

    /// Per-texel median of several single-channel maps.
    static func medianMap(_ maps: [[Float]], count: Int) -> [Float] {
        var out = [Float](repeating: 0, count: count)
        var buf = [Float](repeating: 0, count: maps.count)
        for t in 0..<count {
            for k in 0..<maps.count { buf[k] = maps[k][t] }
            buf.sort()
            out[t] = buf[maps.count / 2]
        }
        return out
    }

    /// Lines the views up with each other. Returns the shifted views and each view's shift.
    /// Lowest correlation (high-passed luminance) for a shift to be applied.
    public static let minMatch: Float = 0.12

    public static func align(views: [[Float]], n: Int, maxShift: Int = 32) -> (views: [[Float]], shifts: [(dx: Int, dy: Int)]) {
        guard views.count >= 2 else { return (views, views.map { _ in (0, 0) }) }
        let lums = views.map { luminance($0, n: n) }
        var shifts = views.map { _ in (dx: 0, dy: 0) }
        for _ in 0..<2 {
            let current = zip(lums, shifts).map { l, s -> [Float] in
                guard s.dx != 0 || s.dy != 0 else { return l }
                var o = [Float](repeating: 0, count: n * n)
                for y in 0..<n { for x in 0..<n { o[y * n + x] = l[min(n - 1, max(0, y + s.dy)) * n + min(n - 1, max(0, x + s.dx))] } }
                return o
            }
            let ref = medianMap(current, count: n * n)
            let hpRef = highPass(ref, w: n, r: 3)
            shifts = lums.map { l in
                let s = shift(of: l, onto: ref, n: n, maxShift: maxShift)
                guard s.dx != 0 || s.dy != 0 else { return s }
                // only trust a shift that clearly matches better than none: on fine, low-contrast surfaces
                // (painted wood, laminate) the correlation peak can be noise, and a wrong shift blurs the median
                let hl = highPass(l, w: n, r: 3)
                let best = ncc(hpRef, hl, m: n, dx: s.dx, dy: s.dy), none = ncc(hpRef, hl, m: n, dx: 0, dy: 0)
                return best >= minMatch && best > none + 0.02 ? s : (dx: 0, dy: 0)
            }
            // remove the common drift so the result stays centred on the sample square
            let mx = shifts.map(\.dx).sorted()[shifts.count / 2], my = shifts.map(\.dy).sorted()[shifts.count / 2]
            shifts = shifts.map { (dx: $0.dx - mx, dy: $0.dy - my) }
        }
        return (zip(views, shifts).map { shifted($0, n: n, dx: $1.dx, dy: $1.dy) }, shifts)
    }

    /// views: rectified n×n RGB textures (linear 0…1), all of the same sample.
    public static func fit(views input: [[Float]], n: Int, normalStrength: Float = 2.0, alignViews: Bool = true) -> Maps? {
        guard !input.isEmpty, input.allSatisfy({ $0.count == n * n * 3 }) else { return nil }
        var views = input
        var alignShift = 0.0
        if alignViews {
            let a = align(views: input, n: n)
            views = a.views
            let mags = a.shifts.map { Double(abs($0.dx) + abs($0.dy)) }.sorted()
            alignShift = mags.isEmpty ? 0 : mags[mags.count / 2]
        }
        let V = views.count
        var albedo = [Float](repeating: 0, count: n * n * 3)
        var rough = [Float](repeating: 0, count: n * n)
        var lum = [Float](repeating: 0, count: n * n)
        var buf = [Float](repeating: 0, count: V)
        // exposure normalisation: scale each view so its median luminance matches the overall median
        var vmed = [Float](repeating: 1, count: V)
        for (k, v) in views.enumerated() {
            var ls: [Float] = []
            ls.reserveCapacity(n * n / 16)
            var i = 0
            while i < n * n { ls.append(0.2126 * v[3 * i] + 0.7152 * v[3 * i + 1] + 0.0722 * v[3 * i + 2]); i += 16 }
            ls.sort()
            vmed[k] = max(1e-4, ls[ls.count / 2])
        }
        let ref = vmed.sorted()[V / 2]
        let gain = vmed.map { ref / $0 }
        for t in 0..<(n * n) {
            for c in 0..<3 {
                for k in 0..<V { buf[k] = views[k][3 * t + c] * gain[k] }
                buf.sort()
                albedo[3 * t + c] = buf[V / 2]
            }
            for k in 0..<V { buf[k] = (0.2126 * views[k][3 * t] + 0.7152 * views[k][3 * t + 1] + 0.0722 * views[k][3 * t + 2]) * gain[k] }
            buf.sort()
            let med = max(1e-4, buf[V / 2]), top = buf[V - 1 - V / 10]
            // highlight ratio 1 (matte) … ≥2.5 (glossy) → roughness 0.9 … 0.15
            let spec = max(0, min(1, (top / med - 1) / 1.5))
            rough[t] = 0.9 - 0.75 * spec
            lum[t] = 0.2126 * albedo[3 * t] + 0.7152 * albedo[3 * t + 1] + 0.0722 * albedo[3 * t + 2]
        }
        // the highlight ratio is noisy per texel: keep only its broad variation (shiny vs matte areas)
        rough = boxBlur(rough, w: n, h: n, r: max(1, n / 32))
        let normal = normalMap(lum: lum, n: n, strength: normalStrength)
        // sharpest view: most fine detail (mean |high-pass| of luminance), exposure-matched
        var bestK = 0, bestE: Float = -1
        for k in 0..<V {
            let hp = highPass(luminance(views[k], n: n), w: n, r: 2)
            var e: Float = 0
            for x in hp { e += abs(x) }
            e *= gain[k]
            if e > bestE { bestE = e; bestK = k }
        }
        let sharp = views[bestK].map { $0 * gain[bestK] }
        let sharpNormal = normalMap(lum: luminance(sharp, n: n), n: n, strength: normalStrength)
        var maps = Maps(n: n, albedo: albedo, roughness: rough, normal: normal, views: V, alignShift: alignShift)
        maps.sharpAlbedo = sharp
        maps.sharpNormal = sharpNormal
        return maps
    }

    /// Tangent-space normal map (encoded 0…1) treating luminance as height (dark grooves/joints low).
    public static func normalMap(lum: [Float], n: Int, strength: Float) -> [Float] {
        var normal = [Float](repeating: 0, count: n * n * 3)
        func L(_ x: Int, _ y: Int) -> Float { lum[min(n - 1, max(0, y)) * n + min(n - 1, max(0, x))] }
        for y in 0..<n {
            for x in 0..<n {
                let dx = (L(x + 1, y) - L(x - 1, y)) * strength
                let dy = (L(x, y + 1) - L(x, y - 1)) * strength
                var nx = -dx, ny = dy, nz: Float = 1          // texture +y is down; tangent +y is up
                let l = (nx * nx + ny * ny + nz * nz).squareRoot()
                nx /= l; ny /= l; nz /= l
                let t = y * n + x
                normal[3 * t] = nx * 0.5 + 0.5; normal[3 * t + 1] = ny * 0.5 + 0.5; normal[3 * t + 2] = nz * 0.5 + 0.5
            }
        }
        return normal

    }

    /// 8-bit sRGB bytes for an RGB or gray float map.
    public static func srgb8(_ x: [Float], gamma: Bool = true) -> [UInt8] {
        x.map { v in
            let c = max(0, min(1, v))
            let s = gamma ? (c <= 0.0031308 ? 12.92 * c : 1.055 * pow(c, 1 / 2.4) - 0.055) : c
            return UInt8(max(0, min(255, (s * 255).rounded())))
        }
    }
}
