import AVFoundation
import SwiftUI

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

struct ProCaptureView: View {
    @EnvironmentObject var settings: SettingsStore
    @StateObject private var cam = ProCamera()
    @State private var name = ""
    @State private var showSettings = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            CameraPreview(session: cam.session).ignoresSafeArea()
            VStack {
                HStack {
                    if cam.active {
                        Label("\(cam.shots) photos", systemImage: "photo.stack").font(.headline.monospacedDigit())
                    } else {
                        TextField("Capture name", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    }
                    Spacer()
                    Text(cam.info).font(.caption2.monospacedDigit())
                    Button { showSettings = true } label: { Image(systemName: "slider.horizontal.3").font(.title3) }
                        .disabled(cam.active)
                }
                .padding(8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                Text("No live poses in this mode: COLMAP solves them on the PC. Overlap shots ~70 %.")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                if let m = cam.message {
                    Text(m).font(.footnote).padding(8).background(.red.opacity(0.8), in: RoundedRectangle(cornerRadius: 8))
                        .onTapGesture { cam.message = nil }
                }
                HStack(spacing: 8) {
                    ForEach(cam.available) { l in
                        Button(l.rawValue) { cam.configure(lens: l) }
                            .font(.caption.bold())
                            .padding(.horizontal, 10).padding(.vertical, 6)
                            .background(cam.lens == l ? Color.yellow : Color.white.opacity(0.2), in: Capsule())
                            .foregroundStyle(cam.lens == l ? .black : .white)
                            .disabled(cam.recordingVideo)
                    }
                }
                HStack {
                    Button { cam.toggleVideo() } label: {
                        Image(systemName: cam.recordingVideo ? "stop.circle.fill" : "video.circle")
                            .font(.system(size: 40)).foregroundStyle(cam.recordingVideo ? .red : .white)
                    }
                    .disabled(!cam.active)
                    .opacity(cam.active ? 1 : 0.3)
                    Spacer()
                    Button { cam.shoot() } label: {
                        Circle().fill(.white).frame(width: 70, height: 70)
                            .overlay(Circle().stroke(.black.opacity(0.3), lineWidth: 2).padding(4))
                    }
                    .disabled(!cam.active)
                    .opacity(cam.active ? 1 : 0.3)
                    Spacer()
                    Button(cam.active ? "Done" : "Start") {
                        if cam.active { cam.end() } else {
                            cam.settings = settings.s
                            cam.begin(name: name.isEmpty ? "Pro" : name)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(cam.active ? .red : .green)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .onAppear { cam.settings = settings.s; cam.startSession() }
        .onDisappear { cam.stopSession() }
        .sheet(isPresented: $showSettings) {
            NavigationStack { SettingsView(section: .pro) }.environmentObject(settings)
                .onDisappear { cam.settings = settings.s; cam.configure(lens: cam.lens) }
        }
    }
}
