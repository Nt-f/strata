import ARKit
import SwiftUI

struct SettingsView: View {
    enum Section_ { case ar, pro, all }
    var section: Section_ = .all
    @EnvironmentObject var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if section != .pro { arSections }
            if section != .ar { proSections }
            if section == .all {
                Section("Rig mode (experimental)") {
                    Toggle("Record LiDAR depth with the wide camera", isOn: $settings.s.rigRecordDepth)
                }
                Section("About") {
                    LabeledContent("Version", value: AppInfo.version)
                    LabeledContent("LiDAR", value: ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) ? "yes" : "no")
                    LabeledContent("4K AR stream", value: ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution != nil ? "yes" : "no")
                    LabeledContent("RoomPlan", value: RoomRecorder.isSupported ? "yes" : "no")
                    Button("Reset all settings") { settings.s = CaptureSettings() }
                }
                Section("Diagnostics") {
                    NavigationLink("View diagnostics log") { DiagnosticsView() }
                    ShareLink("Share diagnostics log", item: Diagnostics.url)
                }
            }
        }
        .navigationTitle("Settings")
        .toolbar { if section != .all { Button("Done") { dismiss() } } }
    }

    @ViewBuilder private var arSections: some View {
        Section {
            Picker("Stream", selection: $settings.s.streamFormat) {
                ForEach(StreamFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            Text(settings.s.streamFormat.help).font(.caption).foregroundStyle(.secondary)
            Picker("Video quality", selection: $settings.s.videoQuality) {
                ForEach(VideoQuality.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Record LiDAR depth (every frame)", isOn: $settings.s.recordDepth)
            Toggle("Also record smoothed depth", isOn: $settings.s.recordSmoothedDepth)
            Toggle("Record ARKit feature tracks", isOn: $settings.s.recordFeatures)
            Toggle("Record IMU (200 Hz)", isOn: $settings.s.recordIMU)
        } header: { Text("AR stream") } footer: { Text("Every camera frame is recorded with its pose, intrinsics, exposure, ISO, white-balance gains and lens position; the PC picks the best ones. IMU and ARKit's tracked points are logged for bundle adjustment.") }

        Section("Full-resolution stills") {
            Toggle("Automatic stills", isOn: $settings.s.autoStills)
            if settings.s.autoStills {
                Stepper(String(format: "Every %.0f cm", settings.s.stillStrideCm), value: $settings.s.stillStrideCm, in: 5...60, step: 5)
                Stepper(String(format: "or every %.0f°", settings.s.stillStrideDeg), value: $settings.s.stillStrideDeg, in: 3...30, step: 1)
            }
            Picker("Format", selection: $settings.s.stillFormat) {
                ForEach(StillFormat.allCases) { Text($0.rawValue).tag($0) }
            }
        }

        Section {
            Toggle("Lock exposure at start", isOn: $settings.s.lockExposure)
            Toggle("Lock white balance at start", isOn: $settings.s.lockWhiteBalance)
            Toggle("Lock focus", isOn: $settings.s.lockFocus)
        } header: { Text("Camera") } footer: { Text("Locked exposure and white balance give consistent colour across views: fewer floaters and colour seams in the splat.") }

        Section {
            Toggle("RoomPlan model", isOn: $settings.s.roomPlan)
            if settings.s.roomPlan {
                Toggle("Restore LiDAR depth under RoomPlan", isOn: $settings.s.roomPlanRestoreDepth)
            }
            Toggle("Scene mesh", isOn: $settings.s.sceneMesh)
            Toggle("Save world map", isOn: $settings.s.saveWorldMap)
        } header: { Text("Extras") } footer: { Text("RoomPlan runs on the same session (walls, doors, furniture as USDZ). It switches the camera to its own format.") }

        Section("Guidance") {
            Toggle("Coverage heat-map + hints", isOn: $settings.s.coverageOverlay)
            Toggle("Speed warnings", isOn: $settings.s.speedWarnings)
            Toggle("Haptics", isOn: $settings.s.haptics)
        }
    }

    @ViewBuilder private var proSections: some View {
        Section("Pro camera") {
            Picker("Photo format", selection: $settings.s.proPhotoFormat) {
                ForEach(ProPhotoFormat.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Maximum resolution (48 MP)", isOn: $settings.s.proMaxResolution)
            Toggle("LiDAR depth with photos (1× + LiDAR lens)", isOn: $settings.s.proLiDARDepth)
            Toggle("Auto-shoot while moving", isOn: $settings.s.proIntervalShooting)
            if settings.s.proIntervalShooting {
                Stepper(String(format: "Every %.0f° turned", settings.s.proIntervalDeg), value: $settings.s.proIntervalDeg, in: 3...30, step: 1)
                Stepper(String(format: "or every %.1f s", settings.s.proIntervalSeconds), value: $settings.s.proIntervalSeconds, in: 0.5...10, step: 0.5)
            }
        }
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
