import AVFoundation
import SwiftUI

struct RigCaptureView: View {
    @EnvironmentObject var settings: SettingsStore
    @StateObject private var rig = RigRecorder()
    @State private var name = ""
    @State private var start = Date()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            RigPreview(rig: rig).ignoresSafeArea()
            VStack(spacing: 8) {
                HStack {
                    if rig.recording {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            Label(timeString(Date().timeIntervalSince(start)), systemImage: "record.circle")
                                .foregroundStyle(.red).font(.headline.monospacedDigit())
                        }
                    } else {
                        TextField("Capture name", text: $name).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                    }
                    Spacer()
                    Text("EXPERIMENTAL").font(.caption2.bold()).padding(4).background(.orange, in: Capsule())
                }
                .padding(8)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                Text(rig.status).font(.caption2.monospacedDigit())
                Text("Wide + 0.5× ultra-wide + LiDAR at once. Poses are solved on the PC as a rigid two-camera rig. Move slowly; keep texture in view.")
                    .font(.caption2).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer()
                if let m = rig.message { Text(m).font(.footnote).padding(8).background(.red.opacity(0.8), in: RoundedRectangle(cornerRadius: 8)) }
                if rig.recording {
                    HStack(spacing: 18) {
                        VStack { Text("\(rig.counts.wide)").font(.headline.monospacedDigit()); Text("wide").font(.caption2) }
                        VStack { Text("\(rig.counts.ultra)").font(.headline.monospacedDigit()); Text("0.5×").font(.caption2) }
                        VStack { Text("\(rig.counts.depth)").font(.headline.monospacedDigit()); Text("depth").font(.caption2) }
                    }
                }
                RecordButton(recording: rig.recording, busy: false) {
                    if rig.recording { rig.stop() } else {
                        rig.settings = settings.s
                        start = Date()
                        rig.start(name: name.isEmpty ? "Rig" : name)
                    }
                }
                .disabled(!rig.supported)
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .onAppear { rig.settings = settings.s; rig.startPreview() }
        .onDisappear { rig.stopPreview() }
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
