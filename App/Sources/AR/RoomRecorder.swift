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
    /// room.usdz + room.json into `folder`. `done` gets a one-line status.
    func stop(exportTo folder: URL, done: @escaping (String) -> Void) {
        finish = { data, error in
            guard let data else {
                done("no room data: \(error?.localizedDescription ?? "unknown")")
                return
            }
            Task {
                do {
                    let room = try await RoomBuilder(options: [.beautifyObjects]).capturedRoom(from: data)
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try room.export(to: folder.appendingPathComponent("room.usdz"), exportOptions: .parametric)
                    let enc = JSONEncoder()
                    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
                    try enc.encode(room).write(to: folder.appendingPathComponent("room.json"))
                    try RoomRecorder.elements(room).write(to: folder.appendingPathComponent("elements.json"))
                    done("exported: \(room.walls.count) walls, \(room.doors.count) doors, \(room.windows.count) windows, \(room.objects.count) objects")
                } catch {
                    done("export failed: \(error.localizedDescription)")
                }
            }
        }
        // RoomPlan expects its session to be driven from the main thread
        DispatchQueue.main.async { self.session.stop(pauseARSession: false) }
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
