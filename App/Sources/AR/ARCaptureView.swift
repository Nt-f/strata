import ARKit
import SceneKit
import SwiftUI

/// ARSCNView host. The view owns the ARSession; the recorder drives it.
struct ARViewContainer: UIViewRepresentable {
    let recorder: ARRecorder
    let showCoverage: Bool

    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        v.automaticallyUpdatesLighting = false
        v.rendersCameraGrain = false
        v.rendersMotionBlur = false
        v.preferredFramesPerSecond = 30           // UI only; capture runs at the camera's rate
        v.scene = SCNScene()
        v.scene.rootNode.addChildNode(context.coordinator.cloud)
        recorder.view = v
        recorder.startPreview()
        context.coordinator.start()
        return v
    }

    func updateUIView(_ v: ARSCNView, context: Context) {
        context.coordinator.cloud.isHidden = !showCoverage
        recorder.viewSize = v.bounds.size
    }

    static func dismantleUIView(_ v: ARSCNView, coordinator: Coordinator) {
        coordinator.stop()
        coordinator.recorder.pause()
    }

    func makeCoordinator() -> Coordinator { Coordinator(recorder: recorder) }

    final class Coordinator {
        let recorder: ARRecorder
        let cloud = SCNNode()
        private var timer: Timer?
        private var busy = false

        init(recorder: ARRecorder) { self.recorder = recorder }

        func start() {
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.refresh() }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        private func refresh() {
            guard !busy, !cloud.isHidden else { return }
            if recorder.state != .recording { if cloud.geometry != nil, recorder.state == .idle { cloud.geometry = nil }; return }
            busy = true
            recorder.coverageGeometry { [weak self] g in
                self?.cloud.geometry = g
                self?.busy = false
            }
        }
    }
}

struct ARCaptureView: View {
    @EnvironmentObject var settings: SettingsStore
    @StateObject private var rec = ARRecorder()
    @StateObject private var overlay = RoomOverlay()
    @State private var name = ""
    @State private var showSettings = false

    var body: some View {
        ZStack {
            ARViewContainer(recorder: rec, showCoverage: settings.s.coverageOverlay)
                .ignoresSafeArea()
            if let h = rec.hud.hintScreen, rec.state == .recording, settings.s.coverageOverlay {
                HintArrow(direction: h, behind: rec.hud.hintBehind)
            }
            VStack(spacing: 8) {
                topBar
                HStack(alignment: .top) {
                    chips
                    ARSideHUD(rec: rec, overlay: overlay)
                }
                Spacer()
                if rec.state == .finishing {
                    HStack(spacing: 8) { ProgressView().tint(.white); Text(rec.hud.saving ?? "Saving…").font(.callout.bold()) }
                        .padding(10).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                }
                if let m = rec.hud.message {
                    Text(m).font(.footnote).padding(8).background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                        .onTapGesture { rec.clearMessage() }
                }
                bottomBar
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .onAppear { rec.settings = settings.s }
        .onChange(of: settings.s) { _, new in if rec.state == .idle { rec.settings = new } }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView(section: .ar) }.environmentObject(settings)
                .onDisappear {
                    rec.settings = settings.s
                    if rec.state == .idle { rec.startPreview() }
                }
        }
    }

    private var topBar: some View {
        HStack {
            if rec.state == .recording {
                Label(timeString(rec.hud.elapsed), systemImage: "record.circle")
                    .foregroundStyle(.red).font(.headline.monospacedDigit())
            } else {
                TextField("Capture name", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 200)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(rec.hud.resolution).font(.caption2.monospacedDigit())
                Text(String(format: "%.0f GB · ~%.0f min", rec.hud.freeGB, rec.hud.minutesLeft))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(rec.hud.minutesLeft < 3 ? .red : .secondary)
            }
            Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3").font(.title3) }
                .disabled(rec.state != .idle)
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var chips: some View {
        StatusStrip(items: chipItems)
    }

    private var chipItems: [Chip] {
        var c: [Chip] = []
        let h = rec.hud
        c.append(Chip(text: h.trackingOK ? "Tracking" : StatusStrip.words(h.tracking), color: h.trackingOK ? .green : .orange))
        c.append(Chip(text: h.depthLive ? "LiDAR" : "LiDAR not working", color: h.depthLive ? .green : .red))
        if h.exposureLocked { c.append(Chip(text: "AE/AWB lock", color: .blue)) }
        if h.tooFast { c.append(Chip(text: "Too fast: slow down", color: .red)) }
        if h.lowLight { c.append(Chip(text: "Low light", color: .orange)) }
        if h.hot { c.append(Chip(text: "Thermal: \(h.thermal)", color: .red)) }
        if h.dropped > 0 { c.append(Chip(text: "\(h.dropped) dropped", color: .orange)) }
        if h.loopPrompt { c.append(Chip(text: "Return to start to close the loop", color: .purple)) }
        if let r = h.room { c.append(Chip(text: r, color: .teal)) }
        switch h.mapping {
        case "mapped": c.append(Chip(text: "Map: ready", color: .green))
        case "extending": c.append(Chip(text: "Map: extending", color: .yellow))
        case "limited", "notAvailable": c.append(Chip(text: "Map not ready: keep moving", color: .yellow))
        default: break
        }
        return c
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if rec.state == .recording {
                HStack(spacing: 14) {
                    stat("\(rec.hud.frames)", "frames")
                    stat("\(rec.hud.depthFrames)", "depth")
                    stat("\(rec.hud.stills)", "stills")
                    stat(String(format: "%.0f%%", rec.hud.coverage * 100), "covered")
                    stat(String(format: "%.0f", rec.hud.fps), "fps")
                }
                SpeedBar(ang: rec.hud.angSpeed, lin: rec.hud.linSpeed)
            }
            HStack {
                Button { rec.takeStill() } label: {
                    ZStack {
                        Circle().stroke(.white.opacity(0.3), lineWidth: 4)
                        Circle().trim(from: 0, to: rec.hud.stillProgress).stroke(.white, lineWidth: 4).rotationEffect(.degrees(-90))
                        Image(systemName: "camera.aperture").font(.title2)
                    }.frame(width: 54, height: 54)
                }
                .disabled(rec.state != .recording)
                .opacity(rec.state == .recording ? 1 : 0.3)
                Spacer()
                RecordButton(recording: rec.state == .recording, busy: rec.state == .finishing) {
                    if rec.state == .idle {
                        rec.settings = settings.s
                        rec.start(name: name.isEmpty ? "Capture" : name)
                    } else {
                        rec.stop()
                    }
                }
                Spacer()
                Color.clear.frame(width: 54, height: 54)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func stat(_ v: String, _ l: String) -> some View {
        VStack(spacing: 0) {
            Text(v).font(.headline.monospacedDigit())
            Text(l).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

func timeString(_ s: Double) -> String {
    let t = Int(s)
    return String(format: "%d:%02d", t / 60, t % 60)
}

struct Chip: Identifiable {
    let text: String
    let color: Color
    var id: String { text }
}

struct FlowChips: View {
    let items: [Chip]
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items) { c in
                    Text(c.text).font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(c.color.opacity(0.8), in: Capsule())
                        .foregroundStyle(.white)
                }
            }
        }
    }
}

struct RecordButton: View {
    let recording: Bool
    let busy: Bool
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 5).frame(width: 78, height: 78)
                if busy {
                    ProgressView().tint(.white)
                } else {
                    RoundedRectangle(cornerRadius: recording ? 8 : 32)
                        .fill(.red)
                        .frame(width: recording ? 34 : 64, height: recording ? 34 : 64)
                }
            }
        }
        .disabled(busy)
        .animation(.easeInOut(duration: 0.2), value: recording)
    }
}

/// Green while slow, red when motion blur / tracking loss becomes likely.
struct SpeedBar: View {
    let ang: Double, lin: Double
    var body: some View {
        let v = min(1, max(ang / 0.9, lin / 0.7))
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.15))
                Capsule().fill(v < 0.5 ? Color.green : v < 0.8 ? Color.yellow : Color.red)
                    .frame(width: g.size.width * v)
            }
        }
        .frame(height: 6)
        .animation(.linear(duration: 0.1), value: v)
    }
}

struct HintArrow: View {
    let direction: CGPoint
    let behind: Bool
    var body: some View {
        GeometryReader { g in
            let r = min(g.size.width, g.size.height) * 0.36
            let c = CGPoint(x: g.size.width / 2 + direction.x * r, y: g.size.height / 2 + direction.y * r)
            VStack(spacing: 2) {
                Image(systemName: "arrow.up.circle.fill")
                    .font(.system(size: 40))
                    .rotationEffect(.radians(atan2(direction.x, -direction.y)))
                Text(behind ? "Turn around: uncovered" : "Not covered yet").font(.caption2.bold())
            }
            .foregroundStyle(.yellow)
            .shadow(radius: 3)
            .position(c)
        }
        .allowsHitTesting(false)
        .animation(.easeOut(duration: 0.3), value: direction)
    }
}

/// Only what needs attention, one per line, in plain words; a single green dot when all is well.
struct StatusStrip: View {
    let items: [Chip]
    private static let fine: [Color] = [.green, .blue, .teal, .gray]

    /// ARKit tracking state → what to do about it.
    static func words(_ t: String) -> String {
        let l = t.lowercased()
        if l.contains("initializing") { return "Starting: move the phone slowly" }
        if l.contains("excessivemotion") { return "Too fast: slow down" }
        if l.contains("insufficientfeatures") { return "Not enough detail: aim at textured areas" }
        if l.contains("relocalizing") { return "Finding its place: point back at where you were" }
        if l.contains("notavailable") { return "Tracking lost" }
        return "Tracking limited"
    }
    var body: some View {
        let problems = items.filter { !Self.fine.contains($0.color) }
        VStack(alignment: .leading, spacing: 4) {
            if problems.isEmpty {
                HStack(spacing: 6) {
                    Circle().fill(.green).frame(width: 10, height: 10)
                    Text("Ready").font(.caption.bold())
                }
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(.black.opacity(0.45), in: Capsule())
            } else {
                ForEach(problems.prefix(3)) { c in
                    Label(c.text, systemImage: c.color == .red ? "exclamationmark.octagon.fill" : "exclamationmark.triangle.fill")
                        .font(.callout.bold())
                        .padding(.horizontal, 10).padding(.vertical, 6)
                        .background(c.color.opacity(0.9), in: Capsule())
                        .foregroundStyle(.white)
                }
            }
        }
    }
}
