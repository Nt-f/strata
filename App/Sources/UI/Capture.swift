import ARKit
import StrataCore
import SwiftUI

// What to capture, where it goes, and what it's called.

/// Plain-language words for each asset kind, used everywhere in the UI.
extension AssetKind {
    var label: String {
        switch self {
        case .room: return "Room scan"
        case .object: return "Objects"
        case .fixture: return "Fixtures"
        case .photos: return "Placement photos"
        case .material: return "Materials"
        case .reference: return "Pro photos"
        case .rig: return "Dual-camera video"
        }
    }

    /// One sentence: what this is and why you'd capture it.
    var explanation: String {
        switch self {
        case .room: return "Walk around the room once. Gives the walls, doors, windows and floor plan, and every other capture lines up to it."
        case .object: return "Furniture and other things in the room (table, sofa, lamp). A detailed photo scan (Apple Object Capture), or a quick LiDAR scan for big pieces."
        case .fixture: return "Small things fixed to walls or ceiling: vents, outlets, switches, lights, smoke detectors. Saves where each one is plus 2 photos."
        case .photos: return "Ordinary photos taken in the room, each stored with where it was taken from."
        case .material: return "A surface's look (wood floor, painted wall, tiles) so it can be recreated: colour, shine and bumps."
        case .reference: return "High-resolution photos (48 MP / ProRAW, any lens). No position tracking."
        case .rig: return "Experimental: records the 1× and 0.5× cameras at once."
        }
    }

    var icon: String {
        switch self {
        case .room: return "cube.transparent"
        case .object: return "chair.lounge"
        case .fixture: return "poweroutlet.type.b"
        case .photos: return "photo.on.rectangle"
        case .material: return "square.grid.3x3.fill"
        case .reference: return "camera"
        case .rig: return "camera.aperture"
        }
    }

    /// The add button in a project ("Scan the room", "Add an object").
    var addTitle: String {
        switch self {
        case .room: return "Scan the room"
        case .object: return "Scan an object"
        case .fixture: return "Mark fixtures"
        case .photos: return "Take placement photos"
        case .material: return "Sample a material"
        case .reference: return "Take Pro photos"
        case .rig: return "Record dual-camera video"
        }
    }
}

/// Something to capture: one project asset kind, or a quick capture that goes to the Library.
enum CaptureTarget: Identifiable {
    case ar(ProjectItem?, AssetKind?)        // nil kind = quick scan (AR + LiDAR stream)
    case pro(ProjectItem?)
    case rig(ProjectItem?)
    case osmo(ProjectItem?)                  // DJI Osmo 360 over Bluetooth, phone tracks the position

    var id: String {
        switch self {
        case .ar(let p, let k): return "ar-\(p?.url.lastPathComponent ?? "-")-\(k?.rawValue ?? "quick")"
        case .pro(let p): return "pro-\(p?.url.lastPathComponent ?? "-")"
        case .rig(let p): return "rig-\(p?.url.lastPathComponent ?? "-")"
        case .osmo(let p): return "osmo-\(p?.url.lastPathComponent ?? "-")"
        }
    }

    static func forKind(_ k: AssetKind, in p: ProjectItem) -> CaptureTarget {
        switch k {
        case .reference: return .pro(p)
        case .rig: return .rig(p)
        default: return .ar(p, k)
        }
    }
}

/// Full-screen capture. Shows the right camera screen; an object's detailed scan replaces the AR
/// screen while it runs (the two can't share the camera).
struct CaptureScreen: View {
    let target: CaptureTarget
    @Environment(\.dismiss) private var dismiss
    @State private var detailed: (folder: URL, name: String)?

    var body: some View {
        Group {
            if let d = detailed {
                DetailedScanScreen(folder: d.folder, name: d.name) { detailed = nil }
            } else {
                switch target {
                case .ar(let p, let k):
                    if ARWorldTrackingConfiguration.isSupported {
                        ARCaptureScreen(project: p, kind: k, onClose: { dismiss() }, onDetailedScan: { f, n in detailed = (f, n) })
                    } else {
                        closeable { Unsupported(text: "This device can't do AR tracking.") }
                    }
                case .osmo(let p):
                    if ARWorldTrackingConfiguration.isSupported {
                        ARCaptureScreen(project: p, kind: .photos, osmo: true, onClose: { dismiss() }, onDetailedScan: { _, _ in })
                    } else {
                        closeable { Unsupported(text: "This device can't do AR tracking.") }
                    }
                case .pro(let p): ProScreen(project: p, onClose: { dismiss() })
                case .rig(let p): RigScreen(project: p, onClose: { dismiss() })
                }
            }
        }
        .background(Color.black)
        .preferredColorScheme(.dark)
    }

    private func closeable<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack {
            HStack { Button("Close") { dismiss() }; Spacer() }.padding()
            Spacer()
            c()
            Spacer()
        }
    }
}

/// Names the next take automatically ("Room 1", "Table 2", "Vent 3") and hands the recorders a
/// fresh project asset folder. Readable from any thread (recorders ask from their own queues).
final class TakeNamer: ObservableObject {
    let project: ProjectItem?
    let kind: AssetKind?
    @Published private(set) var name: String
    private let lock = NSLock()
    private var lockedName: String
    private var stem: String

    init(project: ProjectItem?, kind: AssetKind?) {
        self.project = project
        self.kind = kind
        let st = kind?.stem ?? "Scan"
        stem = st
        let n = project.map { ProjectStore.shared.nextName(in: $0, stem: st) } ?? st
        name = n
        lockedName = n
    }

    /// Use a category as the name stem: "Vent" → "Vent 1", "Vent 2"…
    func setStem(_ s: String) {
        stem = s
        refreshName()
    }

    /// Set an exact name (materials: what the user typed).
    func setName(_ n: String) {
        name = n
        lock.lock(); lockedName = n; lock.unlock()
    }

    /// Picks the next free name for the current stem (after a save, or when the stem changes).
    func refreshName() {
        let n = project.map { ProjectStore.shared.nextName(in: $0, stem: stem) } ?? stem
        setName(n)
    }

    /// While a capture screen is open, every recorder's new folder comes from here.
    func install() {
        guard let project, let kind else { CaptureStore.shared.setAssetProvider(nil); return }
        CaptureStore.shared.setAssetProvider { [weak self] in
            guard let self else { return nil }
            self.lock.lock()
            let t = self.lockedName.trimmingCharacters(in: .whitespaces)
            self.lock.unlock()
            let n = t.isEmpty ? ProjectStore.shared.nextName(in: project, stem: kind.stem) : t
            return ProjectStore.shared.newAsset(in: project, kind: kind, name: n)
        }
    }

    func uninstall() {
        CaptureStore.shared.setAssetProvider(nil)
        if let project {
            ProjectStore.shared.reconcile(project)
            ProjectStore.shared.refresh()
        } else {
            CaptureStore.shared.refresh()
        }
    }

    /// After a save: update project.json and move on to the next free name.
    func advance() {
        if let project {
            ProjectStore.shared.reconcile(project)
            ProjectStore.shared.refresh()
        } else {
            CaptureStore.shared.refresh()
        }
        refreshName()
    }

    /// Deletes a just-saved take (Retake).
    func discard(_ folder: URL) {
        if let project, let a = CaptureStore.shared.asset(for: folder) {
            ProjectStore.shared.deleteAsset(project, id: a.id)
        } else {
            try? FileManager.default.removeItem(at: folder)
            CaptureStore.shared.refresh()
        }
        refreshName()
    }
}

/// What the screen shows after a take is saved.
struct SavedTake: Equatable {
    let folder: URL
    let name: String
    var warning: String?
    var report: QualityReport?
    var checkingQuality = false

    static func == (a: SavedTake, b: SavedTake) -> Bool {
        a.folder == b.folder && a.name == b.name && a.warning == b.warning && a.report?.grade == b.report?.grade
            && a.checkingQuality == b.checkingQuality
    }

    /// Only a clearly bad scan offers a retake; everything else is simply saved.
    var needsRetake: Bool { ["D", "F"].contains(report?.grade ?? "") }
}

/// "Saved ✓" card shown after every take, with what to do next.
struct SavedCard<Extra: View>: View {
    let take: SavedTake
    let anotherTitle: String
    let onAnother: () -> Void
    let onDone: () -> Void
    let onRetake: () -> Void
    @ViewBuilder var extra: Extra

    var body: some View {
        Card {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.green)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Saved \(take.name)").font(.title3.bold())
                    if take.checkingQuality {
                        Text("Checking scan quality…").font(.caption).foregroundStyle(.secondary)
                    } else if let r = take.report {
                        Text("Scan quality \(r.grade)" + (r.issues.first.map { ": \($0.text)" } ?? ""))
                            .font(.caption).foregroundStyle(take.needsRetake ? .orange : .secondary)
                    }
                }
            }
            if let w = take.warning {
                Label(w, systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
            }
            if take.needsRetake {
                Text("This scan looks poor. Retaking usually helps: move slower and keep the phone steady.")
                    .font(.callout)
            }
            extra
            HStack(spacing: 8) {
                if take.needsRetake {
                    SmallButton(title: "Delete & retake", systemImage: "arrow.counterclockwise", role: .destructive, action: onRetake)
                } else {
                    SmallButton(title: anotherTitle, systemImage: "plus", action: onAnother)
                }
                BigButton(title: "Done", color: .green, action: onDone)
            }
        }
    }
}
