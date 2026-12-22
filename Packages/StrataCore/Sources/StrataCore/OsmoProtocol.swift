import Foundation

/// DJI R SDK protocol: the documented Bluetooth remote-control frames of the Osmo 360 / Action cameras
/// (github.com/dji-sdk/Osmo-GPS-Controller-Demo, docs/protocol.md and protocol_data_segment.md).
///
///   0  AA | 1 u16 length (bits 0-9) | 3 type | 4 enc | 5 reserved[3] | 8 u16 seq | 10 u16 crc16(0..<10)
///   12 cmdSet | 13 cmdID | 14 payload | end u32 crc32(everything before it)     little-endian
public enum OsmoProtocol {
    public struct Command: Equatable, Sendable {
        public let set: UInt8, id: UInt8
        public init(_ set: UInt8, _ id: UInt8) { self.set = set; self.id = id }
        public static let key = Command(0x00, 0x11)
        public static let connect = Command(0x00, 0x19)
        public static let status = Command(0x1D, 0x02)
        public static let switchMode = Command(0x1D, 0x04)
        public static let subscribe = Command(0x1D, 0x05)
        public static let modeName = Command(0x1D, 0x06)
    }

    /// Frame types: whether an answer is expected, and answers themselves (bit 5).
    public enum FrameType { public static let noReply: UInt8 = 0x00, reply: UInt8 = 0x01, mustReply: UInt8 = 0x02, answer: UInt8 = 0x20 }

    public struct Frame: Equatable, Sendable {
        public let command: Command
        public let type: UInt8
        public let seq: UInt16
        public let payload: [UInt8]
        public var isAnswer: Bool { type & 0x20 != 0 }
    }

    static let crcSeed: UInt32 = 0x3AA3

    static func crc16(_ d: ArraySlice<UInt8>) -> UInt16 {
        var c = UInt16(crcSeed)
        for b in d { c ^= UInt16(b); for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0xA001 : c >> 1 } }
        return c
    }

    static func crc32(_ d: ArraySlice<UInt8>) -> UInt32 {
        var c = crcSeed
        for b in d { c ^= UInt32(b); for _ in 0..<8 { c = c & 1 != 0 ? (c >> 1) ^ 0xEDB8_8320 : c >> 1 } }
        return c
    }

    static func le(_ v: UInt16) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8)] }
    static func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> (8 * UInt32($0))) & 0xFF) } }
    static func u16(_ d: [UInt8], _ o: Int) -> UInt16 { UInt16(d[o]) | UInt16(d[o + 1]) << 8 }
    static func u32(_ d: [UInt8], _ o: Int) -> UInt32 { UInt32(u16(d, o)) | UInt32(u16(d, o + 2)) << 16 }

    public static func encode(_ c: Command, type: UInt8, seq: UInt16, payload: [UInt8]) -> [UInt8] {
        let n = 18 + payload.count
        precondition(n <= 0x3FF)
        var f: [UInt8] = [0xAA] + le(UInt16(n)) + [type, 0, 0, 0, 0] + le(seq)
        f += le(crc16(f[...]))
        f += [c.set, c.id] + payload
        return f + le(crc32(f[...]))
    }

    /// Reassembles frames from Bluetooth notifications. The camera also sends unrelated 0x55 packets
    /// that can contain 0xAA, so a start byte only counts once the header checksum matches.
    public struct Decoder: Sendable {
        private var buf: [UInt8] = []
        public init() {}

        public mutating func feed(_ d: [UInt8]) -> [Frame] {
            buf += d
            var out: [Frame] = []
            var p = 0
            while p < buf.count {
                guard buf[p] == 0xAA else { p += 1; continue }
                guard buf.count - p >= 12 else { break }
                let n = Int(u16(buf, p + 1) & 0x3FF)
                guard n >= 18, crc16(buf[p..<(p + 10)]) == u16(buf, p + 10) else { p += 1; continue }
                guard buf.count - p >= n else { break }
                guard crc32(buf[p..<(p + n - 4)]) == u32(buf, p + n - 4) else { p += 1; continue }
                out.append(Frame(command: Command(buf[p + 12], buf[p + 13]), type: buf[p + 3], seq: u16(buf, p + 8),
                                 payload: Array(buf[(p + 14)..<(p + n - 4)])))
                p += n
            }
            buf.removeFirst(p)
            return out
        }
    }

    // MARK: payloads

    public static let remoteID: UInt32 = 0x1234_5678

    /// `ask`: true makes the camera show `code` for confirmation; false lets it accept a remote it knows.
    public static func connectRequest(address: [UInt8], ask: Bool, code: UInt16) -> [UInt8] {
        let a = Array(address.prefix(16))
        var p = le(remoteID)
        p.append(UInt8(a.count))
        p += a + [UInt8](repeating: 0, count: 16 - a.count)
        p += [0, 0, 0, 0, 0, ask ? 1 : 0]
        p += le(code)
        return p + [0, 0, 0, 0]
    }

    /// The camera's verdict on a connection request: nil if this frame isn't one.
    public static func connectVerdict(_ f: Frame) -> Bool? {
        guard f.command == .connect, !f.isAnswer, f.payload.count >= 29, f.payload[26] == 2 else { return nil }
        return u16(f.payload, 27) == 0
    }

    public static let connectAnswer: [UInt8] = le(remoteID) + [0, 0, 0, 0, 0]
    /// A short press of the camera's shutter button. In a video mode this would start recording.
    public static let shutterPress: [UInt8] = [0x01, 0x01, 0, 0]
    /// Status twice a second, plus at once when something changes.
    public static let subscribeStatus: [UInt8] = [3, 20, 0, 0, 0, 0]
    public static let panoramicPhoto: UInt8 = 0x3F

    /// The id and trailing bytes are the ones DJI's own demo sends.
    public static func modeSwitch(_ mode: UInt8) -> [UInt8] { le(UInt32(0xFF33_0000)) + [mode, 0x01, 0x47, 0x39, 0x36] }

    /// Bluetooth advertisement check (manufacturer data, company id included).
    public static func isCamera(manufacturerData d: [UInt8]) -> Bool { d.count >= 5 && d[0] == 0xAA && d[1] == 0x08 && d[4] == 0xFA }

    public static func modeName(_ payload: [UInt8]) -> String? {
        guard payload.count >= 2, payload[0] == 1 else { return nil }
        let n = min(Int(payload[1]), 21, payload.count - 2)
        let s = String(decoding: payload[2..<(2 + n)].prefix { $0 != 0 }, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        return s.isEmpty ? nil : s
    }
}

/// Camera status push (1D02).
public struct OsmoStatus: Equatable, Sendable {
    public var mode: UInt8
    public var state: UInt8            // 1 ready, 2 playback, 3 taking a photo or recording
    public var freeMB: UInt32
    public var photosLeft: UInt32
    public var asleep: Bool
    public var temperature: UInt8      // 0 fine, 1 warm, 2 too hot, 3 shutting down
    public var countdown: Double       // the camera's own self-timer, s
    public var battery: Int

    public init?(_ p: [UInt8]) {
        guard p.count >= 38 else { return nil }
        mode = p[0]; state = p[1]
        freeMB = OsmoProtocol.u32(p, 15)
        photosLeft = OsmoProtocol.u32(p, 19)
        asleep = p[28] == 3
        temperature = p[30]
        countdown = min(60, Double(OsmoProtocol.u32(p, 31)) / 1000)
        battery = Int(p[37])
    }

    public var isPhotoMode: Bool { mode == 0x05 || mode == OsmoProtocol.panoramicPhoto }
    /// Both counters: either one alone may read 0 in a mode the firmware doesn't fill in.
    public var isFull: Bool { photosLeft == 0 && freeMB == 0 }
    public var isBusy: Bool { state == 3 || state == 5 }
}

/// Follows one shutter press until the camera reports the photo done.
public struct OsmoShot: Sendable {
    public enum Result: String, Sendable {
        case confirmed          // the camera went busy and back, or its photos-left count dropped
        case accepted           // it acknowledged the press, but its status never showed the photo
        case failed
    }
    public let start: Double
    private let photosLeft: UInt32
    private let countdown: Double
    private var acked = false, refused = false, sawBusy = false, idle = false, dropped = false

    public init(t: Double, status: OsmoStatus) { start = t; photosLeft = status.photosLeft; countdown = status.countdown }

    public mutating func ack(ok: Bool) { if ok { acked = true } else { refused = true } }

    public mutating func update(_ s: OsmoStatus) {
        if s.isBusy { sawBusy = true }
        idle = !s.isBusy
        if s.photosLeft < photosLeft { dropped = true }
    }

    public func result(t: Double) -> Result? {
        if refused { return .failed }
        if idle && (sawBusy || dropped) { return .confirmed }
        let waited = t - start - countdown
        if acked && idle && waited > 6 { return .accepted }
        return waited > 20 ? .failed : nil
    }
}

/// Decides when to press the shutter: once per spot when the phone settles, or on a timer.
public struct OsmoTrigger: Sendable {
    public enum Mode: String, Codable, CaseIterable, Sendable { case still, interval, button }

    public struct Options: Codable, Equatable, Sendable {
        public var mode = Mode.still
        public var minMove = 0.5          // m from the last shot before the next one
        public var delay = 5.0            // s between settling and the shot: time to step out of view
        public var interval = 15.0        // s
        public var mounted = true         // the phone rides on the same pole as the camera
        public var speak = true
        public init() {}
    }

    public enum Phase: Equatable, Sendable {
        case idle
        case noTracking
        case move(Double)                 // metres still to go
        case settling
        case countdown(Double)            // s
        case waitingForCamera
        case fire
    }

    public var options: Options
    private var lastPose: Pose?
    private var lastFire: Double?
    private var stillSince: Double?
    private var stillPose: Pose?
    static let hold = 1.0

    public init(options: Options) { self.options = options }

    public mutating func update(t: Double, pose: Pose?, tracking: Bool, angSpeed: Double, linSpeed: Double, cameraReady: Bool) -> Phase {
        switch options.mode {
        case .button:
            return .idle
        case .interval:
            let base = lastFire ?? stillSince ?? t
            if lastFire == nil, stillSince == nil { stillSince = t }
            let left = base + options.interval - t
            if left > 0 { return .countdown(left) }
            return cameraReady ? .fire : .waitingForCamera
        case .still:
            guard tracking, let pose else { stillSince = nil; return .noTracking }
            // a phone on a pole settles completely; a hand never does. Once settled, allow more before resetting.
            let k = (options.mounted ? 1.0 : 3.0) * (stillSince == nil ? 1 : 2)
            let drifted = stillPose.map { pose.distance(to: $0) > (options.mounted ? 0.05 : 0.15) } ?? false
            if angSpeed > 0.06 * k || linSpeed > 0.04 * k || drifted {
                stillSince = nil; stillPose = nil
            } else if stillSince == nil {
                stillSince = t; stillPose = pose
            }
            if let l = lastPose, pose.distance(to: l) < options.minMove { return .move(options.minMove - pose.distance(to: l)) }
            guard let s = stillSince else { return .settling }
            let still = t - s
            if still < Self.hold { return .settling }
            if still < Self.hold + options.delay { return .countdown(Self.hold + options.delay - still) }
            return cameraReady ? .fire : .waitingForCamera
        }
    }

    public mutating func didFire(t: Double, pose: Pose?) { lastFire = t; if let pose { lastPose = pose } }

    /// The last shot didn't happen: allow another one from the same spot.
    public mutating func retry() { lastPose = nil; stillSince = nil; stillPose = nil }
}
