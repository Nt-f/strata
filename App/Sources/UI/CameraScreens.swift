import AVFoundation
import StrataCore
import SwiftUI

// Camera-only captures (no AR tracking): Pro photos and the experimental dual-camera rig.

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.preview.session = session
        v.preview.videoGravity = .resizeAspect
        return v
    }
    func updateUIView(_ v: PreviewView, context: Context) {}
}

/// "Saved" card for camera-only captures.
struct CameraSavedCard: View {
    let title: String
    let anotherTitle: String
    let onAnother: () -> Void
    let onDone: () -> Void
    var body: some View {
        Card {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
                Text(title).font(.title3.bold())
            }
            HStack(spacing: 8) {
                SmallButton(title: anotherTitle, systemImage: "plus", action: onAnother)
                BigButton(title: "Done", color: .green, action: onDone)
            }
        }
    }
}

struct ProScreen: View {
    let project: ProjectItem?
    let onClose: () -> Void
    @StateObject private var cam = ProCamera()
    @StateObject private var namer: TakeNamer
    @State private var savedText: String?

    init(project: ProjectItem?, onClose: @escaping () -> Void) {
        self.project = project
        self.onClose = onClose
        _namer = StateObject(wrappedValue: TakeNamer(project: project, kind: project == nil ? nil : .reference))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: cam.session).ignoresSafeArea()
            VStack(spacing: 10) {
                CaptureTopBar(title: "Pro photos", subtitle: project?.name ?? "Saved to the Library",
                              recording: cam.active, elapsed: 0, onClose: onClose)
                HStack {
                    if let m = cam.message { ProblemLine(text: m, severe: true) { cam.message = nil } }
                    Spacer()
                }
                Spacer()
                if let s = savedText, !cam.active {
                    CameraSavedCard(title: s, anotherTitle: "More photos", onAnother: { savedText = nil }, onDone: onClose)
                } else {
                    Card {
                        if cam.active {
                            HStack {
                                Text("\(cam.shots) photo\(cam.shots == 1 ? "" : "s")").font(.headline.monospacedDigit())
                                Spacer()
                                Text(cam.info).font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                            }
                        } else {
                            GuideText(step: nil, title: "Full-resolution photos",
                                      detail: "Pick a lens, press Start, then take photos. Positions are worked out on the PC, so overlap each photo with the last one by about two thirds.")
                        }
                        lensPicker
                        if cam.active {
                            HStack(spacing: 12) {
                                Button { cam.toggleVideo() } label: {
                                    Image(systemName: cam.recordingVideo ? "stop.circle.fill" : "video.circle")
                                        .font(.system(size: 40)).foregroundStyle(cam.recordingVideo ? .red : .white)
                                }
                                .accessibilityLabel(cam.recordingVideo ? "Stop video" : "Record video")
                                ShutterButton(count: 0) { cam.shoot() }
                                BigButton(title: "Finish & save", systemImage: "checkmark", color: .green) {
                                    let n = cam.shots
                                    cam.end()
                                    savedText = "Saved \(n) photo\(n == 1 ? "" : "s")"
                                    namer.advance()
                                }
                            }
                        } else {
                            BigButton(title: "Start", systemImage: "camera") {
                                cam.settings = CaptureSettings.load()
                                savedText = nil
                                cam.begin(name: project == nil ? "Pro" : namer.name)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .onAppear {
            namer.install()
            cam.settings = CaptureSettings.load()
            cam.startSession()
        }
        .onDisappear {
            cam.stopSession()
            namer.uninstall()
        }
    }

    private var lensPicker: some View {
        HStack(spacing: 8) {
            ForEach(cam.available) { l in
                Button(l.rawValue) { cam.configure(lens: l) }
                    .font(.subheadline.bold())
                    .padding(.horizontal, 12).padding(.vertical, 7)
                    .background(cam.lens == l ? Color.yellow : Color.white.opacity(0.15), in: Capsule())
                    .foregroundStyle(cam.lens == l ? .black : .white)
                    .disabled(cam.recordingVideo)
            }
        }
    }
}

struct RigScreen: View {
    let project: ProjectItem?
    let onClose: () -> Void
    @StateObject private var rig = RigRecorder()
    @StateObject private var namer: TakeNamer
    @State private var start = Date()
    @State private var savedText: String?

    init(project: ProjectItem?, onClose: @escaping () -> Void) {
        self.project = project
        self.onClose = onClose
        _namer = StateObject(wrappedValue: TakeNamer(project: project, kind: project == nil ? nil : .rig))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RigPreview(rig: rig).ignoresSafeArea()
            VStack(spacing: 10) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    CaptureTopBar(title: "Dual-camera video", subtitle: "Experimental · " + (project?.name ?? "saved to the Library"),
                                  recording: rig.recording, elapsed: Date().timeIntervalSince(start), onClose: onClose)
                }
                HStack {
                    if let m = rig.message { ProblemLine(text: m, severe: true) { rig.message = nil } }
                    Spacer()
                }
                Spacer()
                if let s = savedText, !rig.recording {
                    CameraSavedCard(title: s, anotherTitle: "Record again", onAnother: { savedText = nil }, onDone: onClose)
                } else {
                    Card {
                        if !rig.supported {
                            GuideText(step: nil, title: "Not available", detail: "This device can't record two cameras at once.")
                        } else if rig.recording {
                            HStack(spacing: 18) {
                                stat("\(rig.counts.wide)", "1× frames")
                                stat("\(rig.counts.ultra)", "0.5× frames")
                                stat("\(rig.counts.depth)", "depth")
                            }
                            BigButton(title: "Stop & save", systemImage: "stop.fill", color: .green) {
                                rig.stop()
                                savedText = "Saved"
                                namer.advance()
                            }
                        } else {
                            GuideText(step: nil, title: "1× and 0.5× at once",
                                      detail: "Records both cameras plus LiDAR depth. No live tracking: positions are worked out on the PC. Move slowly.")
                            if !rig.status.isEmpty { Text(rig.status).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                            BigButton(title: rig.ready ? "Start recording" : "Starting cameras…", systemImage: "record.circle",
                                      color: .red, enabled: rig.ready) {
                                rig.settings = CaptureSettings.load()
                                start = Date()
                                savedText = nil
                                rig.start(name: project == nil ? "Rig" : namer.name)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .onAppear {
            namer.install()
            rig.settings = CaptureSettings.load()
            rig.startPreview()
        }
        .onDisappear {
            rig.stopPreview()
            namer.uninstall()
        }
    }

    private func stat(_ v: String, _ l: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(v).font(.headline.monospacedDigit())
            Text(l).font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Preview for the multi-cam session: the layer gets its connection from RigRecorder (wide camera).
struct RigPreview: UIViewRepresentable {
    let rig: RigRecorder
    func makeUIView(context: Context) -> CameraPreview.PreviewView {
        let v = CameraPreview.PreviewView()
        v.preview.videoGravity = .resizeAspect
        rig.previewLayer = v.preview
        return v
    }
    func updateUIView(_ v: CameraPreview.PreviewView, context: Context) {}
}
