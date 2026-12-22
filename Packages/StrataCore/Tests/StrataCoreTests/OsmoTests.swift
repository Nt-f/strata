import XCTest
@testable import StrataCore

/// Reference frames are copied from DJI's own documentation and test files.
final class OsmoTests: XCTestCase {
    func hex(_ s: String) -> [UInt8] {
        let c = Array(s.filter { !$0.isWhitespace })
        return stride(from: 0, to: c.count, by: 2).map { UInt8(String(c[$0...($0 + 1)]), radix: 16)! }
    }
    func statusPayload(mode: UInt8 = 0x3F, state: UInt8 = 1, left: UInt32 = 500, countdownMs: UInt32 = 0) -> [UInt8] {
        var p = [UInt8](repeating: 0, count: 40)            // the Osmo 360 II sends 2 bytes more than documented
        p[0] = mode; p[1] = state; p[37] = 87
        p.replaceSubrange(19..<23, with: OsmoProtocol.le(left))
        p.replaceSubrange(31..<35, with: OsmoProtocol.le(countdownMs))
        return p
    }
    func status(_ state: UInt8 = 1, left: UInt32 = 500, countdownMs: UInt32 = 0) -> OsmoStatus {
        OsmoStatus(statusPayload(state: state, left: left, countdownMs: countdownMs))!
    }
    func at(_ x: Double) -> Pose { Pose(rowMajor: [1, 0, 0, x, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]) }

    func testFramesMatchDJIsExamples() {
        XCTAssertEqual(OsmoProtocol.encode(.switchMode, type: 1, seq: 5, payload: OsmoProtocol.modeSwitch(0x0A)),
                       hex("AA1B000100000000050057EE1D04000033FF0A01473936F4FAE1D0"))
        XCTAssertEqual(OsmoProtocol.encode(.connect, type: 2, seq: 1, payload: OsmoProtocol.connectRequest(
                           address: hex("383456789ABC"), ask: false, code: 0x1FFE)),
                       hex("AA330002000000000100982F00197856341206383456789ABC00000000000000000000000000000000FE1F00000000796C667C"))
        XCTAssertEqual(OsmoProtocol.connectAnswer.count, 9)
        XCTAssertTrue(OsmoProtocol.isCamera(manufacturerData: hex("AA080000FA")))
        XCTAssertFalse(OsmoProtocol.isCamera(manufacturerData: hex("4C0010")))
    }

    func testDecoderSplitJunkAndDamage() {
        let a = OsmoProtocol.encode(.status, type: 0, seq: 7, payload: statusPayload())
        let b = OsmoProtocol.encode(.key, type: 0x20, seq: 8, payload: [0])
        var bad = a; bad[20] ^= 0xFF
        let stream = hex("5511AA220033445566778899AABB") + a + bad + hex("55AA") + b
        for chunk in [1, 7, 20, 500] {
            var d = OsmoProtocol.Decoder()
            var got: [OsmoProtocol.Frame] = []
            for i in stride(from: 0, to: stream.count, by: chunk) { got += d.feed(Array(stream[i..<min(i + chunk, stream.count)])) }
            XCTAssertEqual(got.map(\.seq), [7, 8], "chunk \(chunk)")
            XCTAssertEqual(got.last?.isAnswer, true)
        }
    }

    func testConnectVerdict() {
        func verdict(_ mode: UInt8, _ data: UInt8) -> Bool? {
            var p = OsmoProtocol.connectRequest(address: [1, 2, 3, 4, 5, 6], ask: false, code: 0)
            XCTAssertEqual(p.count, 33)
            p[26] = mode; p[27] = data
            var d = OsmoProtocol.Decoder()
            return OsmoProtocol.connectVerdict(d.feed(OsmoProtocol.encode(.connect, type: 2, seq: 3, payload: p))[0])
        }
        XCTAssertEqual(verdict(2, 0), true)
        XCTAssertEqual(verdict(2, 1), false)
        XCTAssertNil(verdict(0, 0))
    }

    func testStatusAndModeName() {
        let s = status()
        XCTAssertTrue(s.isPhotoMode); XCTAssertFalse(s.isBusy)
        XCTAssertEqual(s.battery, 87); XCTAssertEqual(s.photosLeft, 500)
        XCTAssertEqual(OsmoStatus(statusPayload(mode: 0x38))?.isPhotoMode, false)
        XCTAssertNil(OsmoStatus([1, 2, 3]))
        XCTAssertEqual(OsmoProtocol.modeName([1, 10] + Array("PANO VIDEO".utf8) + [0, 0, 2]), "PANO VIDEO")
        XCTAssertNil(OsmoProtocol.modeName([1, 200]))
    }

    func testShotConfirmation() {
        var s = OsmoShot(t: 0, status: status())
        s.ack(ok: true); s.update(status())
        XCTAssertNil(s.result(t: 1))
        s.update(status(3)); XCTAssertNil(s.result(t: 2))
        s.update(status()); XCTAssertEqual(s.result(t: 3), .confirmed)

        var fast = OsmoShot(t: 0, status: status())           // too quick for the status to show busy
        fast.update(status(1, left: 499)); XCTAssertEqual(fast.result(t: 1), .confirmed)

        var quiet = OsmoShot(t: 0, status: status(countdownMs: 5000))   // the camera's self-timer adds to the wait
        quiet.ack(ok: true); quiet.update(status())
        XCTAssertNil(quiet.result(t: 10)); XCTAssertEqual(quiet.result(t: 11.5), .accepted)

        var no = OsmoShot(t: 0, status: status()); no.ack(ok: false); XCTAssertEqual(no.result(t: 0.1), .failed)
        XCTAssertEqual(OsmoShot(t: 0, status: status()).result(t: 21), .failed)
    }

    /// Runs the trigger at 10 Hz over (duration, end position) legs; returns the shot times.
    func run(_ o: OsmoTrigger.Options, _ legs: [(Double, Double)], jitter: Double = 0, ready: (Double) -> Bool = { _ in true }) -> [Double] {
        var trig = OsmoTrigger(options: o), t = 0.0, x = 0.0, shots: [Double] = []
        for (dur, to) in legs {
            let n = Int(dur * 10), v = (to - x) / dur, x0 = x
            for i in 1...n {
                t += 0.1; x = x0 + v * Double(i) / 10
                if trig.update(t: t, pose: at(x), tracking: true, angSpeed: jitter, linSpeed: abs(v), cameraReady: ready(t)) == .fire {
                    shots.append(t); trig.didFire(t: t, pose: at(x))
                }
            }
        }
        return shots
    }

    func testStillTriggerFiresOncePerSpot() {
        var o = OsmoTrigger.Options(); o.delay = 3
        // settle 10 s, move 0.6 m, settle 10 s, nudge 0.2 m, settle 10 s
        let s = run(o, [(10, 0), (2, 0.6), (10, 0.6), (1, 0.8), (10, 0.8)])
        XCTAssertEqual(s.count, 2, "\(s)")
        XCTAssertEqual(s[0], 4.1, accuracy: 0.25)
        XCTAssertEqual(s[1], 16.1, accuracy: 0.35)
        // being moved again during the countdown cancels it
        XCTAssertEqual(run(o, [(2, 0), (2, 0.6), (2, 0.6), (2, 1.2)]), [])
        // slow carrying isn't "still"
        XCTAssertEqual(run(o, [(30, 0.9)]), [])
        // waits for a busy camera instead of skipping the spot
        let late = run(o, [(12, 0)]) { $0 > 9 }
        XCTAssertEqual(late.count, 1); XCTAssertGreaterThan(late[0], 9)
        // hand tremor: fine in the hand, not on a pole
        XCTAssertEqual(run(o, [(10, 0)], jitter: 0.12), [])
        o.mounted = false
        XCTAssertEqual(run(o, [(10, 0)], jitter: 0.12).count, 1)
    }

    func testRetryNoTrackingIntervalAndButton() {
        var o = OsmoTrigger.Options(); o.delay = 0
        var trig = OsmoTrigger(options: o)
        XCTAssertEqual(trig.update(t: 0, pose: at(0), tracking: false, angSpeed: 0, linSpeed: 0, cameraReady: true), .noTracking)
        trig.didFire(t: 1, pose: at(0))
        guard case .move(let d) = trig.update(t: 5, pose: at(0.1), tracking: true, angSpeed: 0, linSpeed: 0, cameraReady: true) else { return XCTFail() }
        XCTAssertEqual(d, 0.4, accuracy: 1e-9)
        trig.retry()
        _ = trig.update(t: 6, pose: at(0), tracking: true, angSpeed: 0, linSpeed: 0, cameraReady: true)
        XCTAssertEqual(trig.update(t: 7.1, pose: at(0), tracking: true, angSpeed: 0, linSpeed: 0, cameraReady: true), .fire)

        o.mode = .interval; o.interval = 5
        XCTAssertEqual(run(o, [(21, 9)]).count, 4)              // moving doesn't matter
        o.mode = .button
        XCTAssertEqual(run(o, [(21, 0)]), [])
    }
}
