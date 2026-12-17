import ARKit
import SwiftUI

@main
struct StrataApp: App {
    @StateObject private var settings = SettingsStore()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(settings)
                .preferredColorScheme(.dark)
                .onAppear { Diagnostics.launch(); CaptureStore.shared.refresh(); ProjectStore.shared.refresh() }
        }
    }
}

enum CaptureMode: String, CaseIterable, Identifiable {
    case ar = "AR + LiDAR", pro = "Pro Camera", rig = "Rig 0.5×+1×"
    var id: String { rawValue }
}

struct RootView: View {
    @State private var tab = 3
    @State private var mode: CaptureMode = .ar

    var body: some View {
        TabView(selection: $tab) {
            ProjectsView()
                .tabItem { Label("Projects", systemImage: "folder") }
                .tag(3)
            captureTab
                .tabItem { Label("Quick capture", systemImage: "camera.viewfinder") }
                .tag(0)
            LibraryView()
                .tabItem { Label("Library", systemImage: "square.stack.3d.up") }
                .tag(1)
            NavigationStack { SettingsView() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
                .tag(2)
        }
        .safeAreaInset(edge: .top, spacing: 0) { JobsBanner() }
    }

    @ViewBuilder private var captureTab: some View {
        VStack(spacing: 6) {
            Picker("Mode", selection: $mode) {
                ForEach(CaptureMode.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 12)
            // only the visible mode owns the camera: each view starts/stops its session on appear/disappear
            if tab == 0 {
                switch mode {
                case .ar:
                    if ARWorldTrackingConfiguration.isSupported { ARCaptureView() } else { Unsupported(text: "ARKit world tracking is not supported here.") }
                case .pro: ProCaptureView()
                case .rig: RigCaptureView()
                }
            } else {
                Spacer()
            }
        }
        .background(Color.black)
    }
}

struct Unsupported: View {
    let text: String
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text(text).multilineTextAlignment(.center)
        }
        .padding()
    }
}

/// Thin banner while on-phone processing runs (visible from every tab).
struct JobsBanner: View {
    @ObservedObject private var jobs = Jobs.shared
    var body: some View {
        let running = jobs.jobs.values.filter { !$0.done && $0.failed == nil }
        if let j = running.first {
            HStack(spacing: 8) {
                ProgressView(value: j.progress).frame(width: 60)
                Text(j.title).font(.caption.bold()).lineLimit(1)
                Text(j.status).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                if running.count > 1 { Text("+\(running.count - 1)").font(.caption2.bold()) }
            }
            .padding(.horizontal, 12).padding(.vertical, 6)
            .frame(maxWidth: .infinity)
            .background(.ultraThinMaterial)
        }
    }
}
