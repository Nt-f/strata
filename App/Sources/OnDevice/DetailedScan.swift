import RealityKit
import SwiftUI

/// Apple's guided Object Capture for one object asset: its own camera session (the room AR session is
/// paused while this screen is up), photos with LiDAR depth into <asset>/object/oc_images, then the
/// on-device reconstruction job builds object/model_oc.usdz. The LiDAR scan from the AR take stays the
/// object's placement in the room; this gives it the surface detail the LiDAR mesh can't.
@MainActor
final class DetailedScanModel: ObservableObject {
    enum Phase { case starting, ready, detecting, capturing, passDone, finishing, done, failed(String) }
    @Published var phase: Phase = .starting
    @Published var feedback: [String] = []
    @Published var shots = 0
    @Published var passes = 1
    let maxShots: Int
    @Published private(set) var session: ObjectCaptureSession
    let folder: URL
    private var tasks: [Task<Void, Never>] = []
    private var timer: Timer?

    static var isSupported: Bool { ObjectCaptureSession.isSupported }

    init(folder: URL) {
        self.folder = folder
        let s = ObjectCaptureSession()
        session = s
        maxShots = s.maximumNumberOfInputImages
    }

    var images: URL { folder.appendingPathComponent("object/oc_images", isDirectory: true) }
    var checkpoint: URL { folder.appendingPathComponent("object/oc_checkpoint", isDirectory: true) }

    /// Opens Apple's camera a moment after the AR screen let go of it (starting while ARKit still holds
    /// the camera left the session stuck initializing), and gives up with a retry if it never gets ready.
    func start() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            self?.begin()
        }
    }

    private func begin() {
        let fm = FileManager.default
        try? fm.createDirectory(at: images, withIntermediateDirectories: true)
        try? fm.createDirectory(at: checkpoint, withIntermediateDirectories: true)
        // listen first, then start, then read the current state: a state change between start and the
        // first subscription would otherwise be missed and the screen would sit on "Starting camera…"
        tasks.append(Task { [weak self] in
            guard let s = self?.session else { return }
            for await st in s.stateUpdates { self?.onState(st) }
        })
        tasks.append(Task { [weak self] in
            guard let s = self?.session else { return }
            for await f in s.feedbackUpdates { self?.feedback = f.compactMap(Self.text).sorted() }
        })
        tasks.append(Task { [weak self] in
            guard let s = self?.session else { return }
            for await done in s.userCompletedScanPassUpdates where done {
                if case .capturing = self?.phase { self?.phase = .passDone }
            }
        })
        var cfg = ObjectCaptureSession.Configuration()
        cfg.checkpointDirectory = checkpoint
        session.start(imagesDirectory: images, configuration: cfg)
        Diagnostics.log("detailed scan: started for \(folder.lastPathComponent)")
        onState(session.state)
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.shots = self.session.numberOfShotsTaken
                // belt and braces: keep the screen in step with the session even if an update was missed
                if case .starting = self.phase { self.onState(self.session.state) }
            }
        }
        let attempt = session
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            guard let self, self.session === attempt else { return }
            self.onState(self.session.state)
            guard case .starting = self.phase else { return }
            Diagnostics.log("detailed scan: still initializing after 12 s")
            self.phase = .failed("The camera didn't start. Tap Try again.")
        }
    }

    /// A fresh session (one that never got ready can't be restarted).
    func retry() {
        stop()
        session.cancel()
        session = ObjectCaptureSession()
        phase = .starting
        start()
    }

    private func onState(_ st: ObjectCaptureSession.CaptureState) {
        switch st {
        case .initializing: phase = .starting
        case .ready: phase = .ready
        case .detecting: phase = .detecting
        case .capturing: if case .passDone = phase {} else { phase = .capturing }
        case .finishing: phase = .finishing
        case .completed:
            phase = .done
            writeSummary()
            Diagnostics.log("detailed scan: completed, \(shots) photos")
        case .failed(let e):
            phase = .failed(e.localizedDescription)
            Diagnostics.log("detailed scan failed: \(e.localizedDescription)")
        @unknown default: break
        }
    }

    static func text(_ f: ObjectCaptureSession.Feedback) -> String? {
        switch f {
        case .objectTooClose: return "Too close: step back"
        case .objectTooFar: return "Too far: move closer"
        case .movingTooFast: return "Slow down"
        case .environmentTooDark: return "Too dark: add light"
        case .environmentLowLight: return "Low light"
        case .outOfFieldOfView: return "Keep the object in view"
        case .objectNotDetected: return "Object not found"
        default: return nil
        }
    }

    func detect() { _ = session.startDetecting() }
    func capture() { session.startCapturing() }
    func resetBox() { session.resetDetection() }
    func newPass() { session.beginNewScanPass(); passes += 1; phase = .capturing }
    func newPassFlipped() { session.beginNewScanPassAfterFlip(); passes += 1; phase = .detecting }
    func finish() { session.finish() }
    func cancel() { session.cancel(); stop() }

    func stop() {
        tasks.forEach { $0.cancel() }; tasks = []
        timer?.invalidate(); timer = nil
    }

    private func writeSummary() {
        let o: [String: Any] = ["images": "object/oc_images", "photos": shots, "passes": passes,
                                "source": "Apple Object Capture guided session (LiDAR depth in each photo: metric)",
                                "created": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: folder.appendingPathComponent("object/oc_capture.json"))
        }
    }
}

struct DetailedScanScreen: View {
    let folder: URL
    let name: String
    let onClose: () -> Void
    @StateObject private var m: DetailedScanModel

    init(folder: URL, name: String, onClose: @escaping () -> Void) {
        self.folder = folder
        self.name = name
        self.onClose = onClose
        _m = StateObject(wrappedValue: DetailedScanModel(folder: folder))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            ObjectCaptureView(session: m.session).ignoresSafeArea()
            VStack(spacing: 10) {
                HStack {
                    Button { m.cancel(); onClose() } label: {
                        Image(systemName: "xmark.circle.fill").font(.title).symbolRenderingMode(.hierarchical)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Detailed scan · \(name)").font(.headline)
                        if case .capturing = m.phase { Text("Pass \(m.passes) · \(m.shots)/\(m.maxShots) photos").font(.caption.monospacedDigit()) }
                    }
                    .padding(8).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10))
                }
                if !m.feedback.isEmpty {
                    HStack { ForEach(m.feedback, id: \.self) { Text($0).font(.callout.bold()).padding(6).background(.orange.opacity(0.85), in: Capsule()) } }
                }
                Spacer()
                card
            }
            .padding()
        }
        .onAppear { m.start() }
        .onDisappear { m.stop() }
    }

    @ViewBuilder private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            switch m.phase {
            case .starting:
                GuideText(step: nil, title: "Starting camera…", detail: "")
            case .ready:
                GuideText(step: "1 of 3", title: "Point at the object", detail: "Fill most of the screen with it, then tap Continue.")
                Button { m.detect() } label: { Text("Continue").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
            case .detecting:
                GuideText(step: "2 of 3", title: "Check the box", detail: "Drag the box handles so it hugs the object, then start.")
                HStack {
                    Button("Reset box") { m.resetBox() }.buttonStyle(.bordered)
                    Button { m.capture() } label: { Text("Start capture").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).controlSize(.large)
                }
            case .capturing:
                GuideText(step: "3 of 3", title: "Walk slowly around it",
                          detail: "Keep it centred. The ring fills in as photos are taken; the phone takes them for you.")
                Button("Finish now") { m.finish() }.buttonStyle(.bordered)
            case .passDone:
                GuideText(step: nil, title: "Pass \(m.passes) done", detail: "Another pass from higher or lower adds detail. Flip the object to capture its bottom.")
                HStack {
                    Button("Another pass") { m.newPass() }.buttonStyle(.bordered)
                    Button("Flip & scan") { m.newPassFlipped() }.buttonStyle(.bordered)
                    Button { m.finish() } label: { Text("Finish").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent)
                }
            case .finishing:
                HStack { ProgressView(); Text("Saving photos…").font(.headline) }
            case .done:
                GuideText(step: nil, title: "\(m.shots) photos saved", detail: "Building the detailed model now; it shows up on the object's page when ready.")
                Button { ObjectCaptureJob.start(folder: folder, name: name); onClose() } label: {
                    Text("Build model & close").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
            case .failed(let e):
                GuideText(step: nil, title: "Detailed scan failed", detail: e)
                SendDiagnosticsButton(focus: folder)
                HStack {
                    Button("Try again") { m.retry() }.buttonStyle(.bordered)
                    Button("Close") { onClose() }.buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}
