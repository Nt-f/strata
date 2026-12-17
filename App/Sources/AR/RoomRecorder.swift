import ARKit
import Foundation
import RoomPlan
import StrataCore

/// Runs RoomPlan on the AR mode's own ARSession (iOS 17+), so one walk-through yields both the
/// splat dataset and a parametric room model in the same world frame.
final class RoomRecorder: NSObject, RoomCaptureSessionDelegate {
    static var isSupported: Bool { RoomCaptureSession.isSupported }

    let session: RoomCaptureSession
    var onStart: (() -> Void)?
    var onStatus: ((String) -> Void)?
    /// Live model while scanning (main thread, ~2 Hz) for the AR overlay and minimap.
    var onRoom: ((CapturedRoom) -> Void)?
    private var finish: ((CapturedRoomData?, Error?) -> Void)?
    private var lastUpdate = Date.distantPast
    /// The newest live model (every update, not throttled): the fallback when RoomBuilder doesn't finish.
    private let lock = NSLock()
    private var latest: CapturedRoom?
    /// RoomBuilder gets this long; after it the live model is saved instead (the caller's own limit is longer).
    static let buildLimit: Double = 60

    init(arSession: ARSession) {
        session = RoomCaptureSession(arSession: arSession)
        super.init()
        session.delegate = self
    }

    func start() {
        var cfg = RoomCaptureSession.Configuration()
        cfg.isCoachingEnabled = false
        session.run(configuration: cfg)
    }

    /// Stops RoomPlan (keeping the ARSession running), builds the room and writes
    /// room.usdz + room.json + elements.json into `folder`. `done` is called exactly once with a one-line status.
    ///
    /// RoomPlan's final build sometimes never returns (no didEndWith, or RoomBuilder stalls on big or messy
    /// rooms). After `buildLimit` seconds the last live model is saved instead: the same walls, doors and
    /// windows the overlay showed, just without Apple's final clean-up pass (room/source.txt says which).
    func stop(exportTo folder: URL, done: @escaping (String) -> Void) {
        let t0 = Date()
        // a class, not a captured var: the Task below may not touch a captured mutable var
        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            var done: Bool { lock.lock(); defer { lock.unlock() }; return fired }
            func claim() -> Bool { lock.lock(); defer { lock.unlock() }; let first = !fired; fired = true; return first }
        }
        let once = Once()
        let finishOnce: (String) -> Void = { msg in
            if once.claim() { done(msg) } else { Diagnostics.log("room: late result ignored: \(msg)") }
        }
        func elapsed() -> String { String(format: "%.1f s", Date().timeIntervalSince(t0)) }
        finish = { data, error in
            Diagnostics.log("room: didEndWith after \(elapsed()) (data \(data == nil ? "none" : "ok"), error \(error?.localizedDescription ?? "none"))")
            guard let data else {
                finishOnce(self.saveLatest(to: folder, why: "no final data: \(error?.localizedDescription ?? "unknown")"))
                return
            }
            Task {
                do {
                    let room = try await RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
                    guard !once.done else { Diagnostics.log("room: RoomBuilder finished after the limit (\(elapsed())); keeping the live model"); return }
                    try RoomRecorder.write(room, to: folder, source: "RoomBuilder (final, beautified)")
                    finishOnce("exported in \(elapsed()): \(RoomRecorder.summary(room))")
                } catch {
                    finishOnce(self.saveLatest(to: folder, why: "RoomBuilder failed: \(error.localizedDescription)"))
                }
            }
        }
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + RoomRecorder.buildLimit) {
            if !once.done { finishOnce(self.saveLatest(to: folder, why: "final build took over \(Int(RoomRecorder.buildLimit)) s")) }
        }
        // RoomPlan expects its session to be driven from the main thread
        DispatchQueue.main.async { self.session.stop(pauseARSession: false) }
    }

    /// Saves the last live model; returns the status line.
    private func saveLatest(to folder: URL, why: String) -> String {
        lock.lock(); let room = latest; lock.unlock()
        guard let room else { return "\(why); no live model to fall back on" }
        do {
            try RoomRecorder.write(room, to: folder, source: "live model (RoomPlan's final build didn't finish: \(why))")
            return "\(why); saved the live model: \(RoomRecorder.summary(room))"
        } catch {
            return "\(why); live model export failed: \(error.localizedDescription)"
        }
    }

    static func summary(_ room: CapturedRoom) -> String {
        "\(room.walls.count) walls, \(room.doors.count) doors, \(room.windows.count) windows, \(room.objects.count) objects"
    }

    static func write(_ room: CapturedRoom, to folder: URL, source: String) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        // JSON first: it is what anchors the project; the USDZ export is the part most likely to fail
        try enc.encode(room).write(to: folder.appendingPathComponent("room.json"))
        try elements(room).write(to: folder.appendingPathComponent("elements.json"))
        try? (source + "\n").write(to: folder.appendingPathComponent("source.txt"), atomically: true, encoding: .utf8)
        do {
            try room.export(to: folder.appendingPathComponent("room.usdz"), exportOptions: .parametric)
        } catch {
            Diagnostics.log("room: usdz export failed: \(error.localizedDescription)")
        }
    }

    /// Flat, stable element list (docs/FORMAT.md → RoomPlan elements), independent of Apple's Codable layout.
    static func elements(_ room: CapturedRoom) throws -> Data {
        var out: [[String: Any]] = []
        func rowMajor(_ m: simd_float4x4) -> [Double] { Pose(columnMajor: ARRecorder.flat(m)).m }
        func conf(_ c: CapturedRoom.Confidence) -> String {
            switch c { case .high: return "high"; case .medium: return "medium"; case .low: return "low"; @unknown default: return "unknown" }
        }
        func surface(_ x: CapturedRoom.Surface, kind: String) {
            var attrs: [String: Any] = [:]
            if case .door(let open) = x.category { attrs["isOpen"] = open }
            out.append(["id": x.identifier.uuidString, "kind": kind, "category": kind, "attributes": attrs,
                        "parent": x.parentIdentifier?.uuidString ?? NSNull(), "story": x.story,
                        "transform": rowMajor(x.transform),
                        "dimensions": [Double(x.dimensions.x), Double(x.dimensions.y), Double(x.dimensions.z)],
                        "polygon": x.polygonCorners.map { [Double($0.x), Double($0.y), Double($0.z)] },
                        "confidence": conf(x.confidence)])
        }
        room.walls.forEach { surface($0, kind: "wall") }
        room.doors.forEach { surface($0, kind: "door") }
        room.windows.forEach { surface($0, kind: "window") }
        room.openings.forEach { surface($0, kind: "opening") }
        room.floors.forEach { surface($0, kind: "floor") }
        for o in room.objects {
            let category = String(describing: o.category)
            out.append(["id": o.identifier.uuidString, "kind": "object", "category": category,
                        "attributes": ["raw": o.attributes.map { String(describing: $0) }],
                        "parent": o.parentIdentifier?.uuidString ?? NSNull(), "story": o.story,
                        "transform": rowMajor(o.transform),
                        "dimensions": [Double(o.dimensions.x), Double(o.dimensions.y), Double(o.dimensions.z)],
                        "polygon": [] as [Any], "confidence": conf(o.confidence)])
        }
        let doc: [String: Any] = ["version": 1, "story": room.story, "elements": out]
        return try JSONSerialization.data(withJSONObject: doc, options: [.prettyPrinted, .sortedKeys])
    }

    func captureSession(_ session: RoomCaptureSession, didStartWith configuration: RoomCaptureSession.Configuration) {
        DispatchQueue.main.async { self.onStart?() }
    }

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        lock.lock(); latest = room; lock.unlock()
        guard Date().timeIntervalSince(lastUpdate) > 0.5 else { return }
        lastUpdate = Date()
        let msg = "Room: \(room.walls.count) walls · \(room.doors.count + room.openings.count) doors · \(room.objects.count) objects"
        DispatchQueue.main.async { self.onStatus?(msg); self.onRoom?(room) }
    }

    func captureSession(_ session: RoomCaptureSession, didProvide instruction: RoomCaptureSession.Instruction) {
        let text: String?
        switch instruction {
        case .moveCloseToWall: text = "Room: move closer to the wall"
        case .moveAwayFromWall: text = "Room: move away from the wall"
        case .slowDown: text = "Room: slow down"
        case .turnOnLight: text = "Room: more light needed"
        case .lowTexture: text = "Room: low texture"
        case .normal: text = nil
        @unknown default: text = nil
        }
        if let text { DispatchQueue.main.async { self.onStatus?(text) } }
    }

    func captureSession(_ session: RoomCaptureSession, didEndWith data: CapturedRoomData, error: Error?) {
        finish?(data, error)
        finish = nil
    }
}
