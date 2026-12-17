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

struct RootView: View {
    var body: some View {
        TabView {
            ProjectsScreen()
                .tabItem { Label("Projects", systemImage: "folder") }
            LibraryScreen()
                .tabItem { Label("Library", systemImage: "square.stack.3d.up") }
            NavigationStack { SettingsScreen() }
                .tabItem { Label("Settings", systemImage: "gearshape") }
        }
        .safeAreaInset(edge: .top, spacing: 0) { JobsBanner() }
    }
}
