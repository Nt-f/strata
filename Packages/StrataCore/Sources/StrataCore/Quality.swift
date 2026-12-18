import Foundation

/// Post-capture quality report computed from stream/frames.jsonl, so a bad take can be redone on the spot.
public struct QualityReport: Codable, Sendable, Equatable {
    public struct Issue: Codable, Sendable, Equatable {
        public var severity: Int          // 0 info, 1 warning, 2 problem
        public var text: String
    }
    public var frames = 0
    public var duration = 0.0
    public var fps = 0.0
    public var trackingNormal = 0.0       // fraction
    public var limitedReasons: [String: Int] = [:]
    public var depthFraction = 0.0
    public var tooFastFraction = 0.0
    public var pathLength = 0.0           // m
    public var poseJumps = 0              // sudden pose jumps with tracking "normal" (relocalisation / drift snaps)
    public var gaps = 0                   // timestamp gaps > 2.5 frame intervals
    public var medianLux: Double?
    public var exposureRange: Double?     // max/min of exposure·ISO
    public var grade = "?"
    public var score = 0.0                // 0…100
    public var issues: [Issue] = []

    public init() {}

    /// Thresholds shared with the live speed bar (ARCaptureView.SpeedBar: red at 80 % of 0.9 rad/s / 0.7 m/s).
    public static let fastAng = 0.72, fastLin = 0.56, jumpMetres = 0.12

    public static func from(framesJSONL data: Data) -> QualityReport {
        var r = QualityReport()
        var lastT: Double?, lastP: Vec3?, lastTrack = ""
        var dts: [Double] = []
        var lux: [Double] = []
        var expo: [Double] = []
        var normal = 0, depth = 0, fast = 0, reloc = 0
        var times: [Double] = []
        for line in data.split(separator: UInt8(ascii: "\n")) where !line.isEmpty {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let t = (o["t"] as? NSNumber)?.doubleValue else { continue }
            r.frames += 1
            times.append(t)
            let track = o["track"] as? String ?? ""
            // relocalizing = ARKit still looking for the project's saved room: tracking itself is fine
            if track == "normal" { normal += 1 } else if track == "limited:relocalizing" { normal += 1; reloc += 1 } else {
                let reason = track.hasPrefix("limited:") ? String(track.dropFirst(8)) : track
                r.limitedReasons[reason, default: 0] += 1
            }
            if (o["d"] as? Bool) == true { depth += 1 }
            let ang = (o["ang"] as? NSNumber)?.doubleValue ?? 0, lin = (o["lin"] as? NSNumber)?.doubleValue ?? 0
            if ang > fastAng || lin > fastLin { fast += 1 }
            if let l = (o["lux"] as? NSNumber)?.doubleValue { lux.append(l) }
            if let e = (o["exp"] as? NSNumber)?.doubleValue, let iso = (o["iso"] as? NSNumber)?.doubleValue, e > 0, iso > 0 { expo.append(e * iso) }
            if let m = o["pose"] as? [NSNumber], m.count == 16 {
                let p = Vec3(m[3].doubleValue, m[7].doubleValue, m[11].doubleValue)      // row-major translation
                if let q = lastP {
                    let step = (p - q).length
                    if step > jumpMetres, track == "normal", lastTrack == "normal" { r.poseJumps += 1 } else { r.pathLength += step }
                }
                lastP = p
            }
            if let lt = lastT { dts.append(t - lt) }
            lastT = t
            lastTrack = track
        }
        guard r.frames > 1, let t0 = times.first, let t1 = times.last else {
            r.grade = "F"; r.issues = [Issue(severity: 2, text: "No frames recorded")]
            return r
        }
        r.duration = t1 - t0
        let med = median(dts) ?? 1.0 / 30
        r.fps = med > 0 ? 1 / med : 0
        r.gaps = dts.filter { $0 > med * 2.5 }.count
        let n = Double(r.frames)
        r.trackingNormal = Double(normal) / n
        r.depthFraction = Double(depth) / n
        r.tooFastFraction = Double(fast) / n
        r.medianLux = median(lux)
        if let lo = expo.min(), let hi = expo.max(), lo > 0 { r.exposureRange = hi / lo }

        var score = 100.0
        func add(_ sev: Int, _ text: String, _ cost: Double) { r.issues.append(Issue(severity: sev, text: text)); score -= cost }
        if r.trackingNormal < 0.8 {
            let top = r.limitedReasons.max { $0.value < $1.value }?.key ?? "unknown"
            add(2, String(format: "Tracking limited %.0f%% of the time (mostly %@)", (1 - r.trackingNormal) * 100, top), 35)
        } else if r.trackingNormal < 0.95 {
            add(1, String(format: "Tracking limited %.0f%% of the time", (1 - r.trackingNormal) * 100), 10)
        }
        if reloc > 0 {
            add(1, String(format: "Not matched to the project's room for %.0f%% of the take: it's saved in its own position (place it on the PC)",
                          Double(reloc) / n * 100), 5)
        }
        if r.depthFraction < 0.5 { add(2, String(format: "LiDAR depth on only %.0f%% of frames", r.depthFraction * 100), 25) }
        if r.tooFastFraction > 0.15 { add(2, String(format: "Moving too fast %.0f%% of the time: expect blur", r.tooFastFraction * 100), 20) }
        else if r.tooFastFraction > 0.05 { add(1, String(format: "Some fast motion (%.0f%% of frames)", r.tooFastFraction * 100), 7) }
        if r.poseJumps > 0 { add(r.poseJumps > 3 ? 2 : 1, "\(r.poseJumps) sudden pose jump\(r.poseJumps == 1 ? "" : "s") (tracking snapped); the PC re-solve should fix them", Double(min(20, r.poseJumps * 4))) }
        if r.gaps > max(3, r.frames / 100) { add(1, "\(r.gaps) gaps in the frame stream (dropped frames)", 8) }
        if let l = r.medianLux, l < 60 { add(1, String(format: "Dim (about %.0f lux): turn on lights for sharper frames", l), 10) }
        if let e = r.exposureRange, e > 4 { add(0, String(format: "Exposure varied %.1f×; lock exposure for consistent colour", e), 3) }
        if r.duration < 8 { add(1, String(format: "Very short take (%.0f s)", r.duration), 10) }
        r.score = max(0, min(100, score))
        r.grade = r.score >= 85 ? "A" : r.score >= 70 ? "B" : r.score >= 50 ? "C" : "D"
        if r.issues.isEmpty { r.issues = [Issue(severity: 0, text: "Clean take")] }
        return r
    }

    static func median(_ xs: [Double]) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}
