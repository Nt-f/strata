import Foundation

/// Tracking state, as written to the bundle (`normal` | `limited:<reason>` | `notAvailable`).
public enum Track: Equatable, Sendable {
    case normal, limited(String), notAvailable
    public var string: String {
        switch self {
        case .normal: return "normal"
        case .limited(let r): return "limited:\(r)"
        case .notAvailable: return "notAvailable"
        }
    }
}

/// One line of stream/frames.jsonl (docs/FORMAT.md).
public struct FrameRecord: Sendable {
    public var i: Int
    public var t: Double
    public var pose: Pose
    public var K: [Double]              // fx fy cx cy
    public var w: Int, h: Int
    public var track: Track
    public var exposure: Double?        // s
    public var iso: Double?
    public var ev: Double?
    public var lux: Double?
    public var kelvin: Double?
    public var hasDepth: Bool
    public var blur: Double?
    public var angSpeed: Double         // rad/s
    public var linSpeed: Double         // m/s
    public var wbGains: [Double]?       // device white-balance gains r g b
    public var lensPosition: Double?    // 0 (near) … 1 (far)
    public var exposureTargetOffset: Double?
    public var hasSmoothDepth = false
    public var features: Int?           // ARKit raw feature points this frame
    public var torch: Int?              // material mode: torch state requested for this frame (0/1)
    public var torchLevel: Double?      // what the device reported
    public var torchSettling = false    // within a few frames of a toggle

    public init(i: Int, t: Double, pose: Pose, K: [Double], w: Int, h: Int, track: Track,
                exposure: Double? = nil, iso: Double? = nil, ev: Double? = nil, lux: Double? = nil,
                kelvin: Double? = nil, hasDepth: Bool, blur: Double? = nil, angSpeed: Double = 0, linSpeed: Double = 0,
                wbGains: [Double]? = nil, lensPosition: Double? = nil, exposureTargetOffset: Double? = nil,
                hasSmoothDepth: Bool = false, features: Int? = nil) {
        self.i = i; self.t = t; self.pose = pose; self.K = K; self.w = w; self.h = h; self.track = track
        self.exposure = exposure; self.iso = iso; self.ev = ev; self.lux = lux; self.kelvin = kelvin
        self.hasDepth = hasDepth; self.blur = blur; self.angSpeed = angSpeed; self.linSpeed = linSpeed
        self.wbGains = wbGains; self.lensPosition = lensPosition; self.exposureTargetOffset = exposureTargetOffset
        self.hasSmoothDepth = hasSmoothDepth; self.features = features
    }

    /// Hand-written JSON: this runs 30–60× a second, and the field order stays stable for diffing.
    public var jsonLine: String {
        var s = "{\"i\":\(i),\"t\":\(fmt(t, 6)),\"pose\":\(fmtArray(pose.m, 7)),\"K\":\(fmtArray(K, 4)),\"w\":\(w),\"h\":\(h),\"track\":\"\(track.string)\""
        if let v = exposure { s += ",\"exp\":\(fmt(v, 7))" }
        if let v = iso { s += ",\"iso\":\(fmt(v, 1))" }
        if let v = ev { s += ",\"ev\":\(fmt(v, 3))" }
        if let v = lux { s += ",\"lux\":\(fmt(v, 1))" }
        if let v = kelvin { s += ",\"kelvin\":\(fmt(v, 0))" }
        s += ",\"d\":\(hasDepth)"
        if let v = blur { s += ",\"blur\":\(fmt(v, 5))" }
        s += ",\"ang\":\(fmt(angSpeed, 4)),\"lin\":\(fmt(linSpeed, 4))"
        if let v = wbGains { s += ",\"wb\":\(fmtArray(v, 4))" }
        if let v = lensPosition { s += ",\"lens\":\(fmt(v, 4))" }
        if let v = exposureTargetOffset { s += ",\"eto\":\(fmt(v, 3))" }
        if hasSmoothDepth { s += ",\"ds\":true" }
        if let v = features { s += ",\"fp\":\(v)" }
        if let v = torch { s += ",\"torch\":\(v)" }
        if let v = torchLevel { s += ",\"torch_level\":\(fmt(v, 3))" }
        if torchSettling { s += ",\"torch_settling\":true" }
        return s + "}\n"
    }
}

/// One line of stills/stills.jsonl or pro/pro.jsonl.
public struct StillRecord: Sendable {
    public var i: Int
    public var file: String
    public var t: Double
    public var pose: Pose?
    public var K: [Double]?
    public var w: Int, h: Int
    public var track: Track?
    public var exposure: Double?
    public var iso: Double?
    public var hasDepth: Bool
    public var source: String
    public var lens: String?
    public var attitude: [Double]?      // quaternion x y z w (CoreMotion, pro mode)
    public var gravity: [Double]?

    public init(i: Int, file: String, t: Double, pose: Pose?, K: [Double]?, w: Int, h: Int, track: Track?,
                exposure: Double? = nil, iso: Double? = nil, hasDepth: Bool, source: String,
                lens: String? = nil, attitude: [Double]? = nil, gravity: [Double]? = nil) {
        self.i = i; self.file = file; self.t = t; self.pose = pose; self.K = K; self.w = w; self.h = h
        self.track = track; self.exposure = exposure; self.iso = iso; self.hasDepth = hasDepth
        self.source = source; self.lens = lens; self.attitude = attitude; self.gravity = gravity
    }

    public var jsonLine: String {
        var s = "{\"i\":\(i),\"file\":\"\(file)\",\"t\":\(fmt(t, 6))"
        if let p = pose { s += ",\"pose\":\(fmtArray(p.m, 7))" }
        if let k = K { s += ",\"K\":\(fmtArray(k, 4))" }
        s += ",\"w\":\(w),\"h\":\(h)"
        if let tr = track { s += ",\"track\":\"\(tr.string)\"" }
        if let v = exposure { s += ",\"exp\":\(fmt(v, 7))" }
        if let v = iso { s += ",\"iso\":\(fmt(v, 1))" }
        s += ",\"d\":\(hasDepth),\"source\":\"\(source)\""
        if let l = lens { s += ",\"lens\":\"\(l)\"" }
        if let q = attitude { s += ",\"q\":\(fmtArray(q, 6))" }
        if let g = gravity { s += ",\"g\":\(fmtArray(g, 5))" }
        return s + "}\n"
    }
}

/// Fixed-precision number formatting that never emits `nan`/`inf` (invalid JSON).
@inline(__always)
public func fmt(_ v: Double, _ digits: Int) -> String {
    guard v.isFinite else { return "null" }
    if digits == 0 { return String(Int(v.rounded())) }
    var s = String(format: "%.\(digits)f", v)
    // trim trailing zeros to keep lines short
    if s.contains(".") {
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
    }
    if s == "-0" { s = "0" }
    return s
}

public func fmtArray(_ a: [Double], _ digits: Int) -> String {
    "[" + a.map { fmt($0, digits) }.joined(separator: ",") + "]"
}

/// Linear and angular speed between consecutive poses.
public struct MotionTracker: Sendable {
    private var last: (t: Double, pose: Pose)?
    public private(set) var angSpeed = 0.0
    public private(set) var linSpeed = 0.0
    private let smoothing: Double

    public init(smoothing: Double = 0.3) { self.smoothing = smoothing }

    public mutating func update(t: Double, pose: Pose) {
        defer { last = (t, pose) }
        guard let l = last, t > l.t else { return }
        let dt = t - l.t
        let a = pose.angle(to: l.pose) / dt
        let v = pose.distance(to: l.pose) / dt
        angSpeed += smoothing * (a - angSpeed)
        linSpeed += smoothing * (v - linSpeed)
    }
}
