import XCTest
@testable import StrataCore

final class CoreTests: XCTestCase {
    func testCRC32() {
        var c = CRC32()
        c.update(Data("123456789".utf8))
        XCTAssertEqual(c.value, 0xCBF43926)
        var d = CRC32()                                   // chunking must not matter
        d.update(Data("1234".utf8)); d.update(Data("56789".utf8))
        XCTAssertEqual(d.value, 0xCBF43926)
    }

    func testHalf() {
        XCTAssertEqual(DepthRecord.halfBits(0), 0)
        XCTAssertEqual(DepthRecord.halfBits(1), 0x3c00)
        XCTAssertEqual(DepthRecord.halfBits(-2), 0xc000)
        XCTAssertEqual(DepthRecord.halfBits(65504), 0x7bff)
        XCTAssertEqual(DepthRecord.halfBits(1e6), 0x7c00)
        XCTAssertEqual(DepthRecord.halfBits(.nan) & 0x7e00, 0x7e00)
        XCTAssertEqual(DepthRecord.halfBits(5.960464477539063e-08), 0x0001)
        XCTAssertEqual(DepthRecord.halfBits(2.75), 0x4180)
        #if !(os(macOS) && arch(x86_64))
        for v: Float in [0.1, 0.333, 1.2345, 4.5678, 9.87, 0.0001] {    // agree with the hardware conversion
            XCTAssertEqual(DepthRecord.halfBits(v), Float16(v).bitPattern, "\(v)")
        }
        #endif
    }

    func testPose() {
        let c: [Float] = [0, 1, 0, 0, -1, 0, 0, 0, 0, 0, 1, 0, 1, 2, 3, 1]   // column-major: 90° about Z, t=(1,2,3)
        let p = Pose(columnMajor: c)
        XCTAssertEqual(p.translation, Vec3(1, 2, 3))
        XCTAssertEqual(p[0, 1], -1)
        let i = p * p.rigidInverse
        for k in 0..<16 { XCTAssertEqual(i.m[k], Pose.identity.m[k], accuracy: 1e-12) }
        XCTAssertEqual(p.angle(to: .identity), .pi / 2, accuracy: 1e-9)
    }

    func testJSONLines() throws {
        let r = FrameRecord(i: 3, t: 12.5, pose: .identity, K: [1000, 1000, 960, 720], w: 1920, h: 1440,
                            track: .limited("excessiveMotion"), exposure: 0.01, iso: .nan, hasDepth: true, angSpeed: 0.1)
        let line = r.jsonLine
        XCTAssertTrue(line.hasSuffix("}\n"))
        let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as! [String: Any]
        XCTAssertEqual(obj["i"] as? Int, 3)
        XCTAssertEqual(obj["track"] as? String, "limited:excessiveMotion")
        XCTAssertTrue(obj["iso"] is NSNull)
        XCTAssertEqual((obj["pose"] as? [Double])?.count, 16)
        var rt = r
        rt.torch = 1; rt.torchLevel = 0.75; rt.torchSettling = true
        let ot = try JSONSerialization.jsonObject(with: Data(rt.jsonLine.utf8)) as! [String: Any]
        XCTAssertEqual(ot["torch"] as? Int, 1)
        XCTAssertEqual(ot["torch_level"] as? Double, 0.75)
        XCTAssertEqual(ot["torch_settling"] as? Bool, true)
        XCTAssertNil(obj["torch"])
        var r2 = r
        r2.wbGains = [2.1, 1, 1.7]; r2.lensPosition = 0.8; r2.features = 123; r2.hasSmoothDepth = true
        let o2 = try JSONSerialization.jsonObject(with: Data(r2.jsonLine.utf8)) as! [String: Any]
        XCTAssertEqual(o2["fp"] as? Int, 123)
        XCTAssertEqual((o2["wb"] as? [Double])?.count, 3)
        XCTAssertEqual(o2["ds"] as? Bool, true)
        let s = StillRecord(i: 0, file: "000000.jpg", t: 1, pose: nil, K: nil, w: 8064, h: 6048, track: nil,
                            hasDepth: false, source: "pro", lens: "ultrawide", attitude: [0, 0, 0, 1], gravity: [0, -1, 0])
        XCTAssertNoThrow(try JSONSerialization.jsonObject(with: Data(s.jsonLine.utf8)))
    }

    func testStillTrigger() {
        var t = StillTrigger(stride: 0.1, strideAngle: 1, maxAngSpeed: 0.5, maxLinSpeed: 0.5, minInterval: 0.2)
        let p0 = Pose.identity
        XCTAssertTrue(t.shouldFire(t: 0, pose: p0, tracking: true, angSpeed: 0, linSpeed: 0))
        t.didFire(t: 0, pose: p0)
        let p1 = Pose(rowMajor: [1, 0, 0, 0.05, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
        XCTAssertFalse(t.shouldFire(t: 1, pose: p1, tracking: true, angSpeed: 0, linSpeed: 0))
        let p2 = Pose(rowMajor: [1, 0, 0, 0.12, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1])
        XCTAssertFalse(t.shouldFire(t: 0.1, pose: p2, tracking: true, angSpeed: 0, linSpeed: 0))   // too soon
        XCTAssertFalse(t.shouldFire(t: 1, pose: p2, tracking: true, angSpeed: 2, linSpeed: 0))     // too fast
        XCTAssertFalse(t.shouldFire(t: 1, pose: p2, tracking: false, angSpeed: 0, linSpeed: 0))
        XCTAssertTrue(t.shouldFire(t: 1, pose: p2, tracking: true, angSpeed: 0, linSpeed: 0))
    }

    func testCoverage() {
        let m = CoverageMap(voxel: 0.1, wantDirections: 3)
        let pts = [Vec3(1.01, 0.01, 0.01), Vec3(-2.03, 1.04, -0.55)]
        for cam in [Vec3(0, 0, 0), Vec3(0, 3, 0), Vec3(5, 0, 0), Vec3(0, 0, 5)] { m.insert(points: pts, camera: cam) }
        XCTAssertEqual(m.cells.count, 2)
        XCTAssertEqual(m.coverage, 1)
        for (k, _) in m.cells {                     // keys round-trip to the right voxel, negatives included
            let c = m.center(of: k)
            XCTAssertTrue(pts.contains { abs($0.x - c.x) < 0.05 + 1e-9 && abs($0.y - c.y) < 0.05 + 1e-9 && abs($0.z - c.z) < 0.05 + 1e-9 })
        }
    }

    func testProjectManifest() throws {
        XCTAssertEqual(Naming.sanitize("Bedroom (main) – 2nd floor!"), "Bedroom_main_2nd_floor")
        XCTAssertEqual(Naming.sanitize("../../etc"), "etc")
        XCTAssertEqual(Naming.sanitize("🙂"), "untitled")
        let d = Date(timeIntervalSince1970: 1_797_520_000)
        var m = ProjectManifest(id: "Bedroom_" + Naming.stamp(d), name: "Bedroom", created: Naming.iso(d))
        XCTAssertEqual(m.nextName(stem: "Vent"), "Vent 1")
        let id1 = m.newAssetId(name: "Vent 1", date: d)
        m.assets.append(AssetEntry(id: id1, kind: .fixture, name: "Vent 1", created: Naming.iso(d), relocalized: true))
        XCTAssertEqual(m.nextName(stem: "Vent"), "Vent 2")
        let id2 = m.newAssetId(name: "Vent 1", date: d)
        XCTAssertNotEqual(id1, id2)
        m.anchor = id1
        let back = try JSONDecoder().decode(ProjectManifest.self, from: m.encoded())
        XCTAssertEqual(back, m)
        let obj = try JSONSerialization.jsonObject(with: m.encoded()) as! [String: Any]
        XCTAssertEqual(obj["format"] as? String, "strata-project")
        XCTAssertEqual((obj["assets"] as! [[String: Any]])[0]["kind"] as? String, "fixture")
        if let out = ProcessInfo.processInfo.environment["STRATA_TEST_OUT"] {
            try m.encoded().write(to: URL(fileURLWithPath: out).appendingPathComponent("project.json"))
            let b = UprightBox(center: [1, 0.5, 2], size: [1.2, 1, 0.6], yaw: 0.5, supportY: 0, points: 10)
            let c = b.corner(1, -1, 1)
            let j: [String: Any] = ["box": ["center": b.center, "size": b.size, "yaw": b.yaw], "corner_px_ny_pz": [c.x, c.y, c.z]]
            try JSONSerialization.data(withJSONObject: j).write(to: URL(fileURLWithPath: out).appendingPathComponent("box.json"))
        }
    }

    // MARK: box fitting (deterministic synthetic scans)

    struct Scene {
        var rng = SplitMix(seed: 42)
        var pts: [Vec3] = []
        mutating func r(_ a: Double, _ b: Double) -> Double { Double.random(in: a...b, using: &rng) }
        /// Samples visible faces of an upright box (sides listed as "+x","-x","+z","-z","top").
        mutating func box(center c: Vec3, size s: (Double, Double, Double), yaw: Double, faces: [String], n: Int = 2500) {
            let cy = cos(yaw), sy = sin(yaw)
            for i in 0..<n {
                let f = faces[i % faces.count]
                var u = r(-s.0 / 2, s.0 / 2), y = r(-s.1 / 2, s.1 / 2), v = r(-s.2 / 2, s.2 / 2)
                switch f {
                case "+x": u = s.0 / 2
                case "-x": u = -s.0 / 2
                case "+z": v = s.2 / 2
                case "-z": v = -s.2 / 2
                default: y = s.1 / 2
                }
                let nz = r(-0.004, 0.004)
                pts.append(Vec3(c.x + u * cy + v * sy + nz, c.y + y, c.z - u * sy + v * cy + nz))
            }
        }
        mutating func floor(y: Double, around c: Vec3, half: Double, n: Int = 5000) {
            for _ in 0..<n { pts.append(Vec3(c.x + r(-half, half), y + r(-0.004, 0.004), c.z + r(-half, half))) }
        }
    }

    func check(_ b: UprightBox?, size: (Double, Double, Double), center: Vec3, yaw: Double, support: Double,
               tol: Double = 0.025, file: StaticString = #filePath, line: UInt = #line) {
        guard let b else { return XCTFail("no fit", file: file, line: line) }
        XCTAssertEqual(b.supportY, support, accuracy: 0.012, "support", file: file, line: line)
        XCTAssertEqual(b.size[0], size.0, accuracy: tol, "width", file: file, line: line)
        XCTAssertEqual(b.size[1], size.1, accuracy: tol, "height", file: file, line: line)
        XCTAssertEqual(b.size[2], size.2, accuracy: tol, "depth", file: file, line: line)
        XCTAssertEqual(b.center[0], center.x, accuracy: tol, "cx", file: file, line: line)
        XCTAssertEqual(b.center[1], center.y, accuracy: tol, "cy", file: file, line: line)
        XCTAssertEqual(b.center[2], center.z, accuracy: tol, "cz", file: file, line: line)
        var dy = b.yaw - yaw
        while dy > .pi / 2 { dy -= .pi }
        while dy <= -.pi / 2 { dy += .pi }
        XCTAssertEqual(dy, 0, accuracy: 2 * .pi / 180, "yaw", file: file, line: line)
    }

    /// Desk seen from two sides only (L-shaped footprint): PCA would tilt to the diagonal.
    func testBoxFitTwoFaces() {
        var s = Scene()
        let c = Vec3(2, -0.625, -1), yaw = 30 * Double.pi / 180
        s.box(center: c, size: (1.2, 0.75, 0.6), yaw: yaw, faces: ["top", "+x", "+z"])
        s.floor(y: -1.0, around: c, half: 1.6)
        let b = BoxFitter.fit(points: s.pts, seed: Vec3(2, -0.4, -1), radius: 1.5)
        check(b, size: (1.2, 0.75, 0.6), center: c, yaw: yaw, support: -1.0)
        // yaw sign convention: corner (+x, -y, +z) in world, computed independently
        let cx = 0.6 * cos(yaw) + 0.3 * sin(yaw), cz = -0.6 * sin(yaw) + 0.3 * cos(yaw)
        if let b {
            let k = b.corner(1, -1, 1), k2 = b.corner(-1, -1, -1)
            // the box is symmetric under yaw ± π: accept either labelling of the same corner pair
            let d1 = abs(k.x - (c.x + cx)) + abs(k.z - (c.z + cz)), d2 = abs(k2.x - (c.x + cx)) + abs(k2.z - (c.z + cz))
            XCTAssertLessThan(min(d1, d2), 0.05, "corner")
        }
    }

    /// Desk against a wall with a chair nearby: wall removed, chair is a separate component.
    func testBoxFitWallAndNeighbour() {
        var s = Scene()
        let yaw = -20 * Double.pi / 180
        let c = Vec3(0, 0.375, 0)
        s.box(center: c, size: (1.4, 0.75, 0.7), yaw: yaw, faces: ["top", "-z", "+x", "-x"])
        s.floor(y: 0, around: c, half: 1.8)
        // wall behind the desk (touching its +z face), 3 m wide, 2.5 m tall
        let wz = 0.35, cyw = cos(yaw), syw = sin(yaw)
        for _ in 0..<6000 {
            let u = s.r(-1.6, 1.6), y = s.r(0, 2.5)
            s.pts.append(Vec3(c.x + u * cyw + wz * syw, y, c.z - u * syw + wz * cyw))
        }
        s.box(center: Vec3(c.x - 0.2, 0.45, c.z - 1.0), size: (0.5, 0.9, 0.5), yaw: 0.3, faces: ["top", "+x", "-z"])
        let b = BoxFitter.fit(points: s.pts, seed: Vec3(c.x, 0.7, c.z), radius: 1.5)
        check(b, size: (1.4, 0.75, 0.7), center: c, yaw: yaw, support: 0, tol: 0.035)
    }

    /// Vase on a table: the support must be the table top, not the floor.
    func testBoxFitOnTable() {
        var s = Scene()
        s.box(center: Vec3(0, 0.36, 0), size: (1.2, 0.72, 0.6), yaw: 0, faces: ["top", "+x", "+z", "-x"], n: 6000)
        s.floor(y: 0, around: Vec3(0, 0, 0), half: 1.5)
        let v = Vec3(0.2, 0.72 + 0.15, 0.05)
        s.box(center: v, size: (0.16, 0.3, 0.12), yaw: 0.5, faces: ["top", "+x", "+z", "-x", "-z"], n: 1500)
        let b = BoxFitter.fit(points: s.pts, seed: Vec3(v.x, v.y + 0.05, v.z), radius: 0.6)
        check(b, size: (0.16, 0.3, 0.12), center: v, yaw: 0.5, support: 0.72, tol: 0.02)
    }

    /// Writes a zip (with a depth record inside) for the cross-language check in tests/verify_core.py.
    func testZipAndDepthArtifacts() throws {
        let dir = URL(fileURLWithPath: ProcessInfo.processInfo.environment["STRATA_TEST_OUT"] ?? NSTemporaryDirectory())
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var depth = [Float](repeating: 0, count: 256 * 192)
        for k in depth.indices { depth[k] = Float(k % 256) * 0.01 + Float(k / 256) * 0.001 }
        var conf = Data(count: 256 * 192)
        for k in 0..<conf.count { conf[k] = UInt8(k % 3) }
        var bin = Data()
        for i in 0..<3 {
            bin.append(DepthRecord.encode(index: UInt32(i), t: 100 + Double(i) / 60, width: 256, height: 192,
                                          depthF16: DepthRecord.float16(depth), confidence: conf, deflater: StoredDeflate()))
        }
        try bin.write(to: dir.appendingPathComponent("depth.bin"))
        var imu = Data()
        imu.append(IMURecord.encode(kind: .accel, t: 5.25, values: [0.1, -0.98, 0.02]))
        imu.append(IMURecord.encode(kind: .deviceMotion, t: 5.26, values: [0, 0, 0, 1, 0, -1, 0, 0.01, 0.02, 0.03, 0.1, 0.2, 0.3]))
        XCTAssertEqual(imu.count, 2 * IMURecord.size)
        try imu.write(to: dir.appendingPathComponent("imu.bin"))
        let fp = FeatureRecord.encode(frame: 7, t: 9.5, ids: [42, 1 << 40], xyz: [1, 2, 3, -4, -5, -6])
        try fp.write(to: dir.appendingPathComponent("features.bin"))
        let sink = try FileSink(url: dir.appendingPathComponent("test.zip"))
        let z = ZipWriter(sink: sink)
        try z.add(name: "capture.json", data: Data("{\"format\":\"strata-capture\",\"version\":1}".utf8))
        try z.add(name: "stream/depth.bin", data: bin)
        var big = Data(count: 9 << 20)                     // multi-chunk member
        for k in stride(from: 0, to: big.count, by: 4093) { big[k] = UInt8(k & 0xff) }
        try big.write(to: dir.appendingPathComponent("big.bin"))
        try z.add(name: "stream/big.bin", fileURL: dir.appendingPathComponent("big.bin"))
        try z.add(name: "stills/üñí.txt", data: Data())
        try z.finish()
        try sink.close()
        XCTAssertGreaterThan(z.bytesWritten, UInt64(big.count))
    }

    /// Object mesh crop: a box on the floor next to a wall. Object triangles kept, floor and wall dropped,
    /// CAD frame round-trips. Writes the inputs for verify_core.py to cross-check against kit.py.
    func testObjectMeshCrop() throws {
        var V: [Vec3] = []
        var F: [[Int32]] = []
        func quad(_ a: Vec3, _ b: Vec3, _ c: Vec3, _ d: Vec3, n: Int) {
            // n×n grid of quads → triangles
            let base = Int32(V.count)
            for i in 0...n { for j in 0...n {
                let u = Double(i) / Double(n), v = Double(j) / Double(n)
                let p = a * ((1 - u) * (1 - v)) + b * (u * (1 - v)) + c * (u * v) + d * ((1 - u) * v)
                V.append(p)
            } }
            for i in 0..<n { for j in 0..<n {
                let k = base + Int32(i * (n + 1) + j)
                F.append([k, k + Int32(n + 1), k + Int32(n + 2)]); F.append([k, k + Int32(n + 2), k + 1])
            } }
        }
        let yaw = 0.4
        let box = UprightBox(center: [1.0, 0.25, 2.0], size: [0.6, 0.5, 0.4], yaw: yaw, supportY: 0, points: 100)
        func W(_ x: Double, _ y: Double, _ z: Double) -> Vec3 { ObjectMesh.toWorld(Vec3(x, y, z), box: box) }
        // floor 4×4 m around it
        quad(Vec3(-1, 0, 0), Vec3(3, 0, 0), Vec3(3, 0, 4), Vec3(-1, 0, 4), n: 40)
        let floorTris = F.count
        // the box: top + 4 sides (CAD x ±0.3, y ±0.2, z 0…0.5)
        quad(W(-0.3, -0.2, 0.5), W(0.3, -0.2, 0.5), W(0.3, 0.2, 0.5), W(-0.3, 0.2, 0.5), n: 6)
        quad(W(-0.3, -0.2, 0), W(0.3, -0.2, 0), W(0.3, -0.2, 0.5), W(-0.3, -0.2, 0.5), n: 6)
        quad(W(-0.3, 0.2, 0), W(0.3, 0.2, 0), W(0.3, 0.2, 0.5), W(-0.3, 0.2, 0.5), n: 6)
        quad(W(-0.3, -0.2, 0), W(-0.3, 0.2, 0), W(-0.3, 0.2, 0.5), W(-0.3, -0.2, 0.5), n: 6)
        quad(W(0.3, -0.2, 0), W(0.3, 0.2, 0), W(0.3, 0.2, 0.5), W(0.3, -0.2, 0.5), n: 6)
        let boxTris = F.count - floorTris
        // a wall 1 m away (outside the margin)
        quad(Vec3(-1, 0, 3.2), Vec3(3, 0, 3.2), Vec3(3, 2.5, 3.2), Vec3(-1, 2.5, 3.2), n: 20)

        let m = ObjectMesh.crop(vertices: V, faces: F, box: box)
        XCTAssertEqual(m.faces.count, boxTris, "only the box's own triangles survive")
        XCTAssertGreaterThan(m.supportDropped, 0)
        let xs = m.vertices.map(\.x), ys = m.vertices.map(\.y), zs = m.vertices.map(\.z)
        XCTAssertEqual(xs.min()!, -300, accuracy: 0.01); XCTAssertEqual(xs.max()!, 300, accuracy: 0.01)
        XCTAssertEqual(ys.min()!, -200, accuracy: 0.01); XCTAssertEqual(ys.max()!, 200, accuracy: 0.01)
        XCTAssertEqual(zs.min()!, 0, accuracy: 0.01); XCTAssertEqual(zs.max()!, 500, accuracy: 0.01)
        let p = Vec3(0.1, -0.2, 0.3)
        let q = ObjectMesh.toCAD(ObjectMesh.toWorld(p, box: box), box: box)
        XCTAssertEqual((q - p).length, 0, accuracy: 1e-12)
        XCTAssertEqual(m.stl().count, 84 + 50 * m.faces.count)
        if let out = ProcessInfo.processInfo.environment["STRATA_TEST_OUT"] {
            let dir = URL(fileURLWithPath: out)
            let full = ObjectMesh(vertices: V.map { Vec3($0.x * 1000, $0.y * 1000, $0.z * 1000) }, faces: F, trianglesIn: F.count, supportDropped: 0)
            try full.ply(comment: "scene mesh in ARKit world, MILLIMETRES (test input)").write(to: dir.appendingPathComponent("objmesh_scene_mm.ply"))
            try m.ply().write(to: dir.appendingPathComponent("objmesh_crop_mm.ply"))
            let enc = JSONEncoder()
            try enc.encode(box).write(to: dir.appendingPathComponent("objmesh_box.json"))
        }
    }

    func testQualityReport() throws {
        func frames(_ n: Int, fast: Bool = false, limited: Int = 0, jumpAt: Int? = nil, depth: Bool = true) -> Data {
            var s = ""
            for i in 0..<n {
                var x = Double(i) * 0.01
                if let j = jumpAt, i >= j { x += 0.5 }
                let track = i < limited ? "limited:excessiveMotion" : "normal"
                s += "{\"i\":\(i),\"t\":\(Double(i) / 30),\"pose\":[1,0,0,\(x),0,1,0,0,0,0,1,0,0,0,0,1],\"track\":\"\(track)\",\"d\":\(depth),\"ang\":\(fast ? 1.0 : 0.2),\"lin\":0.3,\"lux\":300}\n"
            }
            return Data(s.utf8)
        }
        let good = QualityReport.from(framesJSONL: frames(900))
        XCTAssertEqual(good.grade, "A")
        XCTAssertEqual(good.fps, 30, accuracy: 0.01)
        XCTAssertEqual(good.pathLength, 8.99, accuracy: 0.01)
        let bad = QualityReport.from(framesJSONL: frames(900, fast: true, limited: 400, jumpAt: 500, depth: false))
        XCTAssertEqual(bad.poseJumps, 1)
        XCTAssertEqual(bad.grade, "D")
        XCTAssertTrue(bad.issues.contains { $0.text.contains("excessiveMotion") })
        XCTAssertEqual(QualityReport.from(framesJSONL: Data()).grade, "F")
        if let out = ProcessInfo.processInfo.environment["STRATA_TEST_OUT"] {
            let dir = URL(fileURLWithPath: out)
            let d = frames(900, fast: true, limited: 100, jumpAt: 500)
            try d.write(to: dir.appendingPathComponent("quality_frames.jsonl"))
            try JSONEncoder().encode(QualityReport.from(framesJSONL: d)).write(to: dir.appendingPathComponent("quality_swift.json"))
        }
    }

    /// Material preview: projection/rectification geometry, bins, frame selection, map fit.
    func testMaterialPreview() throws {
        let plane = MaterialPreview.Plane(origin: Vec3(0, 0, 0), normal: Vec3(0, 1, 0), u: Vec3(1, 0, 0), size: 0.6)
        // camera 1 m above the floor looking straight down (camera −Z = world −Y): R columns = cam axes
        // cam x = world x, cam y = world −z, cam z = world +y
        let pose: [Double] = [1, 0, 0, 0,  0, 0, 1, 1,  0, -1, 0, 0,  0, 0, 0, 1]
        let K = [1000.0, 1000, 960, 720]
        let c = MaterialPreview.imageCorners(plane, pose: pose, K: K, w: 1920, h: 1440)
        XCTAssertNotNil(c)
        // top-left corner = −u +v; v = n × u = (0,1,0)×(1,0,0) = (0,0,−1) → world (−0.3, 0, −0.3), i.e. image up-left
        XCTAssertEqual(c![0].x, 660, accuracy: 1e-6); XCTAssertEqual(c![0].y, 420, accuracy: 1e-6)
        XCTAssertEqual(c![2].x, 1260, accuracy: 1e-6); XCTAssertEqual(c![2].y, 1020, accuracy: 1e-6)
        XCTAssertEqual(MaterialPreview.bin(plane, camera: Vec3(0, 1, 0)), 0)
        XCTAssertEqual(MaterialPreview.bin(plane, camera: Vec3(0.7, 0.7, -0.01)), 1)      // az ≈ +1° (v = n×u = −z), tilt 45°
        XCTAssertNil(MaterialPreview.bin(plane, camera: Vec3(1, 0.1, 0)))                 // too oblique
        let cands = (0..<100).map { MaterialPreview.Candidate(index: $0, bin: $0 % 3, sharpness: Double($0 % 7)) }
        let sel = MaterialPreview.select(cands, perBin: 4)
        XCTAssertEqual(sel.count, 12)
        XCTAssertEqual(Set(sel.map { $0 % 3 }).count, 3)
        // fit: 9 views of a checker, one with a highlight in a corner; albedo must ignore it
        let n = 32
        var views: [[Float]] = []
        for k in 0..<9 {
            var v = [Float](repeating: 0, count: n * n * 3)
            for y in 0..<n { for x in 0..<n {
                let a: Float = ((x / 8 + y / 8) % 2 == 0) ? 0.2 : 0.6
                let hl: Float = (k == 0 && x < 8 && y < 8) ? 0.9 : 0
                for ch in 0..<3 { v[3 * (y * n + x) + ch] = a + hl }
            } }
            views.append(v)
        }
        let m = try XCTUnwrap(MaterialPreview.fit(views: views, n: n))
        XCTAssertEqual(m.albedo[0], 0.2, accuracy: 0.01)
        XCTAssertEqual(m.albedo[3 * (0 * n + 8)], 0.6, accuracy: 0.01)
        XCTAssertEqual(m.roughness[5 * n + 20], 0.9, accuracy: 0.01)        // matte texel
        // normal flat inside a checker cell, tilted at an edge
        XCTAssertEqual(m.normal[3 * (4 * n + 4) + 2], 1.0, accuracy: 0.01)
        XCTAssertLessThan(m.normal[3 * (4 * n + 8) + 2], 0.99)
        XCTAssertEqual(m.sharpAlbedo.count, n * n * 3)
        XCTAssertEqual(m.sharpNormal.count, n * n * 3)
    }

    /// Material preview alignment: drifted views of a plank-like texture are shifted back into place,
    /// and the aligned median is much closer to the truth than the plain median.
    func testMaterialPreviewAlignment() throws {
        let n = 256
        // seeded: the same views every run
        struct SplitMix: RandomNumberGenerator {
            var s: UInt64
            mutating func next() -> UInt64 {
                s &+= 0x9E3779B97F4A7C15
                var z = s
                z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9
                z = (z ^ (z >> 27)) &* 0x94D049BB133111EB
                return z ^ (z >> 31)
            }
        }
        var rng = SplitMix(s: 42)
        // truth: diagonal planks with grain and dark joints, edge-padded so shifts sample real texture
        let pad = 24, N = n + 2 * pad
        var truth = [Float](repeating: 0, count: N * N)
        // per-plank brightness and grain phase vary (like real wood): not exactly periodic
        func hash(_ a: Int, _ b: Int) -> Float {
            var h = UInt32(truncatingIfNeeded: a &* 73856093 ^ b &* 19349663)
            h = (h ^ (h >> 13)) &* 0x5bd1e995; h ^= h >> 15
            return Float(h % 1000) / 1000
        }
        for y in 0..<N { for x in 0..<N {
            let u = x + y, w = x - y + 1000
            let row = u / 40, plank = w / 90 + (row % 2) * 45 / 90
            let joint: Float = (u % 40 < 2 || (w + (row % 2) * 45) % 90 < 2) ? 0.25 : 1
            let grain = 0.08 * sin(Float(w) * (0.3 + 0.1 * hash(row, plank)) + 6 * hash(plank, row))
            truth[y * N + x] = (0.4 + 0.3 * hash(row, plank) + grain) * joint
        } }
        func crop(_ ox: Int, _ oy: Int, gain: Float) -> [Float] {
            var v = [Float](repeating: 0, count: n * n * 3)
            for y in 0..<n { for x in 0..<n {
                let a = truth[(y + pad + oy) * N + x + pad + ox] * gain + Float.random(in: -0.02...0.02, using: &rng)
                for c in 0..<3 { v[3 * (y * n + x) + c] = a }
            } }
            return v
        }
        var offsets: [(Int, Int)] = []
        var views: [[Float]] = []
        for k in 0..<11 {
            let o = k == 0 ? (0, 0) : (Int.random(in: -14...14, using: &rng), Int.random(in: -14...14, using: &rng))
            offsets.append(o)
            views.append(crop(o.0, o.1, gain: Float.random(in: 0.85...1.15, using: &rng)))
        }
        let a = MaterialPreview.align(views: views, n: n)
        // shifts are recovered up to the common offset removed by align()
        // (the per-texel median shrugs off an odd view that locks onto a repeat of the pattern)
        let rel = zip(a.shifts, offsets).map { (s, o) in (s.dx + o.0, s.dy + o.1) }
        let agree = rel.filter { abs($0.0 - rel[0].0) <= 1 && abs($0.1 - rel[0].1) <= 1 }.count
        XCTAssertGreaterThanOrEqual(agree, rel.count - 2, "shifts \(rel)")
        // sharpness: error of the median against the (re-centred) truth
        func err(_ m: MaterialPreview.Maps, cx: Int, cy: Int) -> Double {
            var e = 0.0, c = 0
            for y in 32..<(n - 32) { for x in 32..<(n - 32) {
                let t = truth[(y + pad + cy) * N + x + pad + cx]
                e += Double(abs(m.albedo[3 * (y * n + x)] - t)); c += 1
            } }
            return e / Double(c)
        }
        let aligned = try XCTUnwrap(MaterialPreview.fit(views: views, n: n))
        let plain = try XCTUnwrap(MaterialPreview.fit(views: views, n: n, alignViews: false))
        let ea = err(aligned, cx: rel[0].0, cy: rel[0].1)
        let ep = (-16...16).flatMap { dy in (-16...16).map { dx in err(plain, cx: dx, cy: dy) } }.min()!
        XCTAssertLessThan(ea, 0.03)
        XCTAssertLessThan(ea, ep * 0.6, "aligned \(ea) vs plain \(ep)")
        XCTAssertGreaterThan(aligned.alignShift, 0)
        // featureless views (noise only): no shift is trusted, so nothing gets smeared around
        let flat = (0..<7).map { _ in (0..<(n * n * 3)).map { _ in 0.5 + Float.random(in: -0.01...0.01, using: &rng) } }
        let fa = MaterialPreview.align(views: flat, n: n)
        XCTAssertTrue(fa.shifts.allSatisfy { $0.dx == 0 && $0.dy == 0 }, "\(fa.shifts)")
    }

    /// Splat fusion upsampling: a flat floor gets ~up² times the points (finer cells fill), and a depth
    /// step is not bridged by interpolated points.
    func testSplatFusionUpsample() throws {
        let w = 32, h = 24, W = 320, H = 240
        let K = [250.0, 250, 160, 120]
        let pose: [Double] = [1, 0, 0, 0,  0, 0, 1, 1.5,  0, -1, 0, 0,  0, 0, 0, 1]   // 1.5 m above, looking down
        var a = SplatFusion(voxel: 0.004), b = SplatFusion(voxel: 0.004)
        let flat = [Float](repeating: 1.5, count: w * h)
        a.add(depth: flat, conf: nil, w: w, h: h, K: K, W: W, H: H, pose: pose, stride: 1) { _, _ in (0.5, 0.5, 0.5) }
        b.add(depth: flat, conf: nil, w: w, h: h, K: K, W: W, H: H, pose: pose, stride: 1, upsample: 3) { _, _ in (0.5, 0.5, 0.5) }
        XCTAssertGreaterThan(b.count, a.count * 5)
        var capped = SplatFusion(voxel: 0.004)
        capped.maxCells = 100
        capped.add(depth: flat, conf: nil, w: w, h: h, K: K, W: W, H: H, pose: pose, stride: 1, upsample: 3) { _, _ in (0.5, 0.5, 0.5) }
        XCTAssertEqual(capped.count, 100)
        XCTAssertGreaterThan(capped.droppedAtCap, 0)
        // a step from 1.0 m to 1.5 m between columns 15 and 16: no points at depths in between
        var step = flat
        for y in 0..<h { for x in 0..<16 { step[y * w + x] = 1.0 } }
        var c = SplatFusion(voxel: 0.004)
        c.add(depth: step, conf: nil, w: w, h: h, K: K, W: W, H: H, pose: pose, stride: 1, upsample: 3) { _, _ in (0.5, 0.5, 0.5) }
        let ys = c.gaussians(minFrames: 1).map(\.p.y)            // world y = 1.5 − depth
        XCTAssertTrue(ys.allSatisfy { abs($0 - 0.5) < 0.01 || abs($0 - 0.0) < 0.01 }, "bridged points: \(ys.filter { $0 > 0.01 && $0 < 0.49 }.prefix(5))")
    }

    /// Splat fusion: a floor seen from two poses lands at y = 0 with the right colour; PLY layout.
    func testSplatFusion() throws {
        var f = SplatFusion(voxel: 0.05)
        let w = 64, h = 48, W = 640, H = 480
        let K = [500.0, 500, 320, 240]
        for k in 0..<3 {
            let x = Double(k) * 0.05
            let pose: [Double] = [1, 0, 0, x,  0, 0, 1, 1.5,  0, -1, 0, 0,  0, 0, 0, 1]   // looking straight down from 1.5 m
            f.add(depth: [Float](repeating: 1.5, count: w * h), conf: nil, w: w, h: h, K: K, W: W, H: H, pose: pose, stride: 1) { _, _ in (0.8, 0.4, 0.1) }
        }
        let g = f.gaussians(minFrames: 2)
        XCTAssertGreaterThan(g.count, 100)
        for s in g { XCTAssertEqual(s.p.y, 0, accuracy: 1e-9); XCTAssertEqual(s.rgb.0, 0.8, accuracy: 1e-6) }
        let ply = SplatFusion.ply(g)
        let header = String(decoding: ply.prefix(600), as: UTF8.self)
        XCTAssertTrue(header.contains("element vertex \(g.count)"))
        let hdrLen = ply.range(of: Data("end_header\n".utf8))!.upperBound
        XCTAssertEqual(ply.count - hdrLen, g.count * 17 * 4)
        if let out = ProcessInfo.processInfo.environment["STRATA_TEST_OUT"] {
            try ply.write(to: URL(fileURLWithPath: out).appendingPathComponent("splat_preview.ply"))
        }
    }

    func testCoverageGaps() {
        // a 4 x 3 m floor sampled every 5 cm, with a 0.6 x 0.6 m hole at (1, 1) and a bite out of the edge
        var pts: [(Double, Double)] = []
        for i in 0..<80 { for k in 0..<60 {
            let x = Double(i) * 0.05, z = Double(k) * 0.05
            if abs(x - 1.0) < 0.3 && abs(z - 1.0) < 0.3 { continue }       // the missed spot
            if x > 3.4 && z > 2.4 { continue }                               // open to the outside: not a gap
            pts.append((x, z))
        } }
        let gaps = CoverageGaps.find(xz: pts)
        XCTAssertEqual(gaps.count, 1, "\(gaps.map { ($0.center, $0.area) })")
        if let g = gaps.first {
            XCTAssertEqual(g.center.0, 1.0, accuracy: 0.15)
            XCTAssertEqual(g.center.1, 1.0, accuracy: 0.15)
            XCTAssertEqual(g.area, 0.36, accuracy: 0.2)
        }
        // fully covered: nothing
        var full: [(Double, Double)] = []
        for i in 0..<40 { for k in 0..<40 { full.append((Double(i) * 0.05, Double(k) * 0.05)) } }
        XCTAssertTrue(CoverageGaps.find(xz: full).isEmpty)
        XCTAssertTrue(CoverageGaps.find(xz: []).isEmpty)

        // the app's input: one centre per occupied 25 cm cell (binned per mesh anchor, duplicates allowed)
        var centres: [(Double, Double)] = []
        for i in -8..<8 { for k in -6..<6 {
            if (i == 2 || i == 3) && k == 1 { continue }                       // a 0.5 x 0.25 m miss
            let c = ((Double(i) + 0.5) * 0.25, (Double(k) + 0.5) * 0.25)
            centres.append(c); if i % 3 == 0 { centres.append(c) }
        } }
        let g2 = CoverageGaps.find(xz: centres, cell: 0.25, minPerCell: 1)
        XCTAssertEqual(g2.count, 1)
        XCTAssertEqual(g2.first?.area ?? 0, 0.125, accuracy: 1e-9)
        XCTAssertEqual(g2.first?.center.0 ?? 0, 0.75, accuracy: 1e-9)
    }

    func testQualityRelocalizingIsNotATrackingFailure() {
        var lines: [String] = []
        for k in 0..<300 {
            let x = Double(k) * 0.01
            lines.append("{\"t\":\(Double(k) / 30),\"track\":\"limited:relocalizing\",\"d\":true,\"pose\":[1,0,0,\(x),0,1,0,0,0,0,1,0,0,0,0,1]}")
        }
        let r = QualityReport.from(framesJSONL: Data(lines.joined(separator: "\n").utf8))
        XCTAssertEqual(r.trackingNormal, 1, accuracy: 1e-9)
        XCTAssertFalse(r.issues.contains { $0.text.hasPrefix("Tracking limited") })
        XCTAssertTrue(r.issues.contains { $0.text.contains("Not matched to the project's room") })
        XCTAssertEqual(r.grade, "A")
    }
}
