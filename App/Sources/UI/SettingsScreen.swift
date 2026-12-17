import ARKit
import SwiftUI

/// Settings tab. The few choices that matter up front; raw recording switches under Advanced.
struct SettingsScreen: View {
    @EnvironmentObject var settings: SettingsStore

    var body: some View {
        Form {
            Section {
                Picker("Video", selection: $settings.s.streamFormat) {
                    ForEach(StreamFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Video quality", selection: $settings.s.videoQuality) {
                    ForEach(VideoQuality.allCases) { Text($0.rawValue).tag($0) }
                }
            } header: {
                Text("Scanning")
            } footer: {
                Text(settings.s.streamFormat.help + " Project captures choose what they need automatically (objects always use 1440p · 60 fps).")
            }

            Section {
                Toggle("Take photos automatically", isOn: $settings.s.autoStills)
                if settings.s.autoStills {
                    Stepper(String(format: "Every %.0f cm moved", settings.s.stillStrideCm), value: $settings.s.stillStrideCm, in: 5...60, step: 5)
                    Stepper(String(format: "or every %.0f° turned", settings.s.stillStrideDeg), value: $settings.s.stillStrideDeg, in: 3...30, step: 1)
                }
                Picker("Photo format", selection: $settings.s.stillFormat) {
                    ForEach(StillFormat.allCases) { Text($0.rawValue).tag($0) }
                }
            } header: {
                Text("Photos during scans")
            } footer: {
                Text("Full-resolution photos are taken for you while you move during room, object and quick scans.")
            }

            Section("On-screen help") {
                Toggle("Coverage dots and arrow", isOn: $settings.s.coverageOverlay)
                Toggle("Warn when moving too fast", isOn: $settings.s.speedWarnings)
                Toggle("Vibrate", isOn: $settings.s.haptics)
            }

            Section {
                Picker("Photo format", selection: $settings.s.proPhotoFormat) {
                    ForEach(ProPhotoFormat.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("48 MP", isOn: $settings.s.proMaxResolution)
                Toggle("Save LiDAR depth with photos", isOn: $settings.s.proLiDARDepth)
                Toggle("Shoot automatically while moving", isOn: $settings.s.proIntervalShooting)
                if settings.s.proIntervalShooting {
                    Stepper(String(format: "Every %.0f° turned", settings.s.proIntervalDeg), value: $settings.s.proIntervalDeg, in: 3...30, step: 1)
                    Stepper(String(format: "or every %.1f s", settings.s.proIntervalSeconds), value: $settings.s.proIntervalSeconds, in: 0.5...10, step: 0.5)
                }
            } header: {
                Text("Pro photos")
            }

            Section {
                NavigationLink("Advanced recording") { AdvancedSettings() }
                NavigationLink("Diagnostics log") { DiagnosticsView() }
                SendDiagnosticsButton()
            } footer: {
                Text("Something went wrong? Send diagnostics packs the app log and your latest captures' logs into one file to share. No photos or 3D data are included.")
            }

            Section("About") {
                LabeledContent("Version", value: AppInfo.version)
                LabeledContent("LiDAR", value: ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) ? "Yes" : "No")
                LabeledContent("4K scanning", value: ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution != nil ? "Yes" : "No")
                LabeledContent("RoomPlan", value: RoomRecorder.isSupported ? "Yes" : "No")
                Button("Reset all settings", role: .destructive) { settings.s = CaptureSettings() }
            }
        }
        .navigationTitle("Settings")
    }
}

/// The raw recording switches, for the PC pipeline. Defaults are right for almost everyone.
struct AdvancedSettings: View {
    @EnvironmentObject var settings: SettingsStore

    var body: some View {
        Form {
            Section {
                Toggle("LiDAR depth (every frame)", isOn: $settings.s.recordDepth)
                Toggle("Also ARKit's smoothed depth", isOn: $settings.s.recordSmoothedDepth)
                Toggle("ARKit feature points", isOn: $settings.s.recordFeatures)
                Toggle("Motion sensors (200 Hz)", isOn: $settings.s.recordIMU)
                Toggle("Scene mesh", isOn: $settings.s.sceneMesh)
                Toggle("World map", isOn: $settings.s.saveWorldMap)
            } header: {
                Text("Recorded with every scan")
            } footer: {
                Text("Room scans always save the mesh and world map: the project needs them.")
            }
            Section {
                Toggle("Lock exposure", isOn: $settings.s.lockExposure)
                Toggle("Lock white balance", isOn: $settings.s.lockWhiteBalance)
                Toggle("Lock focus", isOn: $settings.s.lockFocus)
            } header: {
                Text("Camera (locked when recording starts)")
            } footer: {
                Text("Locked exposure and white balance keep colours consistent between views.")
            }
            Section {
                Toggle("RoomPlan in quick scans", isOn: $settings.s.roomPlan)
                Toggle("Keep LiDAR depth on under RoomPlan", isOn: $settings.s.roomPlanRestoreDepth)
            } header: {
                Text("RoomPlan")
            }
            Section("Dual-camera video") {
                Toggle("Record LiDAR depth", isOn: $settings.s.rigRecordDepth)
            }
        }
        .navigationTitle("Advanced recording")
    }
}

struct DiagnosticsView: View {
    @State private var text = ""
    var body: some View {
        ScrollView {
            Text(text).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle("Diagnostics")
        .onAppear { text = Diagnostics.text() }
        .toolbar { ShareLink(item: Diagnostics.url) }
    }
}
