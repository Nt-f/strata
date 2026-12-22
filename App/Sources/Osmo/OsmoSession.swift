import ARKit
import AVFoundation
import Foundation
import StrataCore

/// One Osmo 360 photo session: decides when to shoot, presses the camera's shutter, and logs where
/// the phone was for every 360° photo (osmo/shots.jsonl). Main thread only.
final class OsmoSession: ObservableObject {
    let remote = OsmoRemote()

    @Published var options: OsmoTrigger.Options {
        didSet {
            guard options != oldValue else { return }
            trigger.options = options
            if let d = try? JSONEncoder().encode(options) { UserDefaults.standard.set(d, forKey: Self.key) }
        }
    }
    @Published private(set) var phase: OsmoTrigger.Phase = .idle
    @Published private(set) var shots = 0
    @Published private(set) var shooting = false
    @Published private(set) var problem: String?

    private struct Pending {
        var shot: OsmoShot
        let index: Int
        let pose: Pose?
        let track: String
        let trigger: String
        let wall: Date
        let mode: UInt8
    }

    private static let key = "osmo.options.v1"
    private weak var rec: ARRecorder?
    private var trigger: OsmoTrigger
    private var pending: Pending?
    private var file: AppendFile?
    private var timer: Timer?
    private var index = 0
    private var failures = 0
    private let voice = AVSpeechSynthesizer()
    private let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    init(rec: ARRecorder) {
        self.rec = rec
        let o = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(OsmoTrigger.Options.self, from: $0) }
            ?? OsmoTrigger.Options()
        options = o
        trigger = OsmoTrigger(options: o)
        remote.onStatus = { [weak self] s in self?.pending?.shot.update(s) }
        remote.onShutterAnswer = { [weak self] ok in self?.pending?.shot.ack(ok: ok) }
    }

    /// The recorder created its folder: start logging and watching.
    func begin(folder: URL) {
        let dir = folder.appendingPathComponent("osmo", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        file = AppendFile(dir.appendingPathComponent("shots.jsonl"), label: "osmo")
        trigger = OsmoTrigger(options: options)
        shots = 0
        index = 0
        failures = 0
        problem = nil
        pending = nil
        shooting = false
        if options.speak {
            // playback category: heard even with the silent switch on
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.mixWithOthers])
            try? AVAudioSession.sharedInstance().setActive(true)
        }
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in self?.tick() }
    }

    /// Before the recorder stops: log a shot still in flight and seal the file.
    func end() {
        timer?.invalidate()
        timer = nil
        if let p = pending { write(p, result: p.shot.result(t: CACurrentMediaTime())?.rawValue ?? "unfinished") }
        pending = nil
        shooting = false
        phase = .idle
        file?.close()
        file = nil
    }

    func shootNow() { fire("button") }

    private func tick() {
        guard file != nil, let rec else { return }
        let now = CACurrentMediaTime()
        if let p = pending {
            if let r = p.shot.result(t: now) { finish(p, r) }
            return
        }
        let pose = currentPose
        let next = trigger.update(t: now, pose: pose, tracking: rec.hud.trackingOK, angSpeed: rec.hud.angSpeed,
                                  linSpeed: rec.hud.linSpeed, cameraReady: remote.canShoot)
        if next == .fire { fire(options.mode.rawValue) } else if next != phase { phase = next }
    }

    private var currentPose: Pose? {
        (rec?.session?.currentFrame?.camera.transform).map { Pose(columnMajor: ARRecorder.flat($0)) }
    }

    private func fire(_ why: String) {
        guard file != nil, pending == nil, let rec, let s = remote.status else { return }
        let now = CACurrentMediaTime(), pose = currentPose
        guard remote.pressShutter() else { phase = .waitingForCamera; return }
        pending = Pending(shot: OsmoShot(t: now, status: s), index: index, pose: rec.hud.trackingOK ? pose : nil,
                          track: rec.hud.tracking, trigger: why, wall: Date(), mode: s.mode)
        index += 1
        shooting = true
        phase = .fire
        trigger.didFire(t: now, pose: pose)
        rec.takeStill(source: "osmo")       // the phone's own photo, pose and LiDAR depth from the same spot
    }

    private func finish(_ p: Pending, _ r: OsmoShot.Result) {
        write(p, result: r.rawValue)
        pending = nil
        shooting = false
        if r == .failed {
            failures += 1
            problem = "The camera didn't take that photo"
            Diagnostics.log("osmo: shot \(p.index) failed")
            say("Photo failed. Check the camera.")
            if failures < 2 { trigger.retry() }
        } else {
            failures = 0
            problem = nil
            shots += 1
            say(options.mode == .still ? "\(shots). Move." : "\(shots)")
        }
    }

    private func write(_ p: Pending, result: String) {
        var s = "{\"i\":\(p.index),\"t\":\(fmt(p.shot.start, 6)),\"time\":\"\(iso.string(from: p.wall))\""
        if let pose = p.pose { s += ",\"pose\":\(fmtArray(pose.m, 7))" }
        s += ",\"track\":\"\(p.track)\",\"trigger\":\"\(p.trigger)\",\"mounted\":\(options.mounted),\"mode\":\(p.mode)"
        s += ",\"done\":\(fmt(CACurrentMediaTime(), 6)),\"result\":\"\(result)\"}\n"
        file?.append(s)
    }

    private func say(_ t: String) {
        guard options.speak else { return }
        voice.speak(AVSpeechUtterance(string: t))
    }
}
