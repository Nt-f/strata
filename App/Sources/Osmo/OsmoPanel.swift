import StrataCore
import SwiftUI

/// Bottom card of the Osmo 360 capture: connect the camera, choose when it shoots, then shoot.
struct OsmoPanel: View {
    @ObservedObject var osmo: OsmoSession
    @ObservedObject var remote: OsmoRemote
    let recording: Bool
    let canStart: Bool
    let onStart: () -> Void
    let onSave: () -> Void

    var body: some View {
        Card {
            cameraRow
            if recording { shootingView } else if remote.link == .ready { setupView }
        }
    }

    // MARK: camera

    @ViewBuilder private var cameraRow: some View {
        switch remote.link {
        case .off(let why):
            GuideText(step: nil, title: "Bluetooth is off", detail: why)
        case .searching:
            HStack(spacing: 10) { ProgressView(); Text("Looking for your Osmo…").font(.headline) }
            if remote.found.isEmpty {
                Text("Switch the camera on. If the DJI Mimo app is connected to it, close Mimo first.").font(.callout)
            }
            ForEach(remote.found) { f in
                BigButton(title: "Connect \(f.name)", systemImage: "dot.radiowaves.left.and.right") { remote.connect(f) }
            }
        case .connecting:
            HStack(spacing: 10) { ProgressView(); Text("Connecting…").font(.headline) }
        case .pairing(let code):
            HStack(spacing: 10) { ProgressView(); Text("Confirm on the camera").font(.headline) }
            Text(code.map { "The camera should show the code \($0). Accept it there within 20 seconds." }
                 ?? "If the camera asks, accept the connection on its screen.").font(.callout)
        case .failed(let why):
            GuideText(step: nil, title: "Not connected", detail: why)
            BigButton(title: "Try again", systemImage: "arrow.clockwise") { remote.searchAgain() }
        case .ready:
            HStack(spacing: 14) {
                Label(remote.cameraName ?? "Osmo", systemImage: "checkmark.circle.fill").foregroundStyle(.green).lineLimit(1)
                Spacer()
                if let s = remote.status {
                    Label("\(s.battery)%", systemImage: "battery.75percent").foregroundStyle(s.battery < 20 ? .orange : .primary)
                    Label("\(s.photosLeft)", systemImage: "photo").accessibilityLabel("\(s.photosLeft) photos left")
                }
            }
            .font(.subheadline.weight(.semibold).monospacedDigit())
            if let p = cameraProblem { Label(p, systemImage: "exclamationmark.triangle.fill").font(.callout.bold()).foregroundStyle(.orange) }
            if remote.status != nil, !remote.isPhotoMode {
                SmallButton(title: "Switch camera to 360° photo", systemImage: "camera.rotate") { remote.switchToPhoto() }
            }
        }
    }

    private var cameraProblem: String? {
        guard let s = remote.status else { return "Waiting for the camera's status…" }
        if s.asleep { return "The camera is asleep: wake it" }
        if s.temperature >= 2 { return "The camera is too hot: let it cool" }
        if !remote.isPhotoMode { return "The camera is in \(remote.modeName ?? "another") mode" }
        if s.isFull { return "The camera's storage is full" }
        return s.temperature == 1 ? "The camera is getting hot" : nil
    }

    // MARK: before starting

    @ViewBuilder private var setupView: some View {
        Picker("When to shoot", selection: $osmo.options.mode) {
            Text("When still").tag(OsmoTrigger.Mode.still)
            Text("Interval").tag(OsmoTrigger.Mode.interval)
            Text("Button").tag(OsmoTrigger.Mode.button)
        }
        .pickerStyle(.segmented)
        switch osmo.options.mode {
        case .still:
            Text("Shoots once at each spot, after the phone settles.").font(.callout)
            Stepper("Time to step away: \(Int(osmo.options.delay)) s", value: $osmo.options.delay, in: 0...30, step: 1)
            Stepper(String(format: "Next spot after %.1f m", osmo.options.minMove), value: $osmo.options.minMove, in: 0.2...3, step: 0.1)
        case .interval:
            Text("Shoots on a timer, moving or not.").font(.callout)
            Stepper("Every \(Int(osmo.options.interval)) s", value: $osmo.options.interval, in: 3...120, step: 1)
        case .button:
            Text("Shoots when you press the button on this screen.").font(.callout)
        }
        Toggle("Phone is on the same pole", isOn: $osmo.options.mounted)
        Toggle("Say when to move", isOn: $osmo.options.speak)
        Text(osmo.options.mounted
             ? "Clamp the phone so it can't shift. Its position is saved with every 360° photo. Set 120 MP and lock exposure on the camera."
             : "Only the phone's position is saved, not the camera's. Set 120 MP and lock exposure on the camera.")
            .font(.caption).foregroundStyle(.secondary)
        BigButton(title: "Start", systemImage: "record.circle", color: .red, enabled: canStart && remote.isPhotoMode, action: onStart)
    }

    // MARK: shooting

    @ViewBuilder private var shootingView: some View {
        GuideText(step: nil, title: headline, detail: "\(osmo.shots) 360° photo\(osmo.shots == 1 ? "" : "s") so far")
        if let p = osmo.problem { Text(p).font(.callout.bold()).foregroundStyle(.orange) }
        HStack(spacing: 12) {
            ShutterButton(count: 0) { osmo.shootNow() }
                .disabled(osmo.shooting || !remote.canShoot)
                .opacity(osmo.shooting || !remote.canShoot ? 0.4 : 1)
            BigButton(title: "Finish & save", systemImage: "checkmark", color: .green, enabled: !osmo.shooting, action: onSave)
        }
    }

    private var headline: String {
        if osmo.shooting { return "Taking the photo: keep still" }
        guard remote.link == .ready else { return "Camera disconnected" }
        switch osmo.phase {
        case .idle: return "Press the white button to shoot"
        case .noTracking: return "Finding position: point the phone at the room"
        case .move(let d): return String(format: "Move %.1f m to the next spot", max(0.1, d))
        case .settling: return "Hold still…"
        case .countdown(let s): return "Photo in \(Int(s.rounded(.up)))"
        case .waitingForCamera: return "Waiting for the camera…"
        case .fire: return "Taking the photo: keep still"
        }
    }
}
