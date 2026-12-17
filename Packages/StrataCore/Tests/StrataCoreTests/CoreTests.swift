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
}
