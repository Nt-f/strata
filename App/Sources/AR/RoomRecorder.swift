import ARKit
import Foundation
import RoomPlan

/// Runs RoomPlan on the AR mode's own ARSession (iOS 17+), so one walk-through yields both the
/// splat dataset and a parametric room model in the same world frame.
final class RoomRecorder: NSObject, RoomCaptureSessionDelegate {
    static var isSupported: Bool { RoomCaptureSession.isSupported }

    let session: RoomCaptureSession
    var onStart: (() -> Void)?
    var onStatus: ((String) -> Void)?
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
                    done("exported: \(room.walls.count) walls, \(room.doors.count) doors, \(room.windows.count) windows, \(room.objects.count) objects")
                } catch {
                    done("export failed: \(error.localizedDescription)")
                }
            }
        }
        session.stop(pauseARSession: false)
    }

    func captureSession(_ session: RoomCaptureSession, didStartWith configuration: RoomCaptureSession.Configuration) {
        DispatchQueue.main.async { self.onStart?() }
    }

    func captureSession(_ session: RoomCaptureSession, didUpdate room: CapturedRoom) {
        guard Date().timeIntervalSince(lastUpdate) > 0.5 else { return }
        lastUpdate = Date()
        let msg = "Room: \(room.walls.count) walls · \(room.doors.count + room.openings.count) doors · \(room.objects.count) objects"
        DispatchQueue.main.async { self.onStatus?(msg) }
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
