import StrataCore
import SwiftUI

struct ProjectsView: View {
    @EnvironmentObject var settings: SettingsStore
    @ObservedObject private var store = ProjectStore.shared
    @State private var newName = ""
    @State private var path: [ProjectItem] = []
    @FocusState private var nameFocused: Bool

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    HStack {
                        TextField("New project name (e.g. Bedroom)", text: $newName)
                            .focused($nameFocused)
                            .submitLabel(.go)
                            .onSubmit(create)
                        Button("Create", action: create)
                            .buttonStyle(.borderedProminent)
                            .disabled(newName.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
                Section("Projects") {
                    if store.projects.isEmpty {
                        Text("Name a project, then scan the room first: it becomes the frame every other asset is placed in.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    ForEach(store.projects) { p in
                        NavigationLink(value: p) { ProjectCard(project: p) }
                    }
                    .onDelete { idx in idx.map { store.projects[$0] }.forEach(store.delete) }
                }
            }
            .navigationTitle("Projects")
            .navigationDestination(for: ProjectItem.self) { p in ProjectDetailView(project: p).environmentObject(settings) }
            .onAppear { store.refresh() }
        }
    }

    private func create() {
        let n = newName.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, let p = try? store.create(name: n) else { return }
        newName = ""
        nameFocused = false
        path = [p]
    }

    private func summary(_ p: ProjectItem) -> String {
        guard let m = p.manifest else { return "" }
        let counts = Dictionary(grouping: m.assets, by: \.kind).map { "\($0.value.count) \($0.key.stem.lowercased())" }.sorted()
        return counts.isEmpty ? "empty" : counts.joined(separator: " · ")
    }
}

/// Identifiable wrapper for presenting a capture screen.
struct CaptureRequest: Identifiable {
    let kind: AssetKind
    var id: String { kind.rawValue }
}

struct ProjectDetailView: View {
    let project: ProjectItem
    @EnvironmentObject var settings: SettingsStore
    @ObservedObject private var store = ProjectStore.shared
    @State private var manifest: ProjectManifest?
    @State private var capture: CaptureRequest?
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var shareURL: URL?
    @State private var renaming = false
    @State private var newName = ""

    private let order: [AssetKind] = [.room, .object, .fixture, .photos, .material, .reference, .rig]

    var body: some View {
        List {
            Section { ProjectChecklist(manifest: manifest) { capture = CaptureRequest(kind: $0) } } header: { Text("Progress") }
            Section {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
                    ForEach(order, id: \.self) { k in
                        Button { capture = CaptureRequest(kind: k) } label: {
                            VStack(spacing: 4) {
                                Image(systemName: icon(k)).font(.title2)
                                Text(k.title).font(.caption2).multilineTextAlignment(.center)
                            }
                            .frame(maxWidth: .infinity, minHeight: 64)
                        }
                        .buttonStyle(.bordered)
                        .tint(k == .room && manifest?.anchor == nil ? .orange : .blue)
                    }
                }
                .padding(.vertical, 4)
                if manifest?.anchor == nil {
                    Label("Scan the room first: its world map becomes the project frame, so objects, fixtures and photos land in the right place.",
                          systemImage: "info.circle").font(.caption)
                }
            } header: { Text("Capture") }

            ForEach(order, id: \.self) { k in
                let list = (manifest?.assets ?? []).filter { $0.kind == k }
                if !list.isEmpty {
                    Section(k.title + "s") {
                        ForEach(list, id: \.id) { a in
                            NavigationLink {
                                AssetDetailView(folder: project.url.appendingPathComponent("assets").appendingPathComponent(a.id), name: a.name, kind: a.kind)
                            } label: { row(a) }
                        }
                            .onDelete { idx in
                                idx.map { list[$0].id }.forEach { store.deleteAsset(project, id: $0) }
                                reload()
                            }
                    }
                }
            }

            Section("Transfer") {
                Button {
                    exporting = true
                    DispatchQueue.global(qos: .userInitiated).async {
                        let u = try? store.exportZip(project) { p in DispatchQueue.main.async { progress = p } }
                        DispatchQueue.main.async { exporting = false; shareURL = u }
                    }
                } label: {
                    if exporting { ProgressView(value: progress) } else { Label("Export project ZIP", systemImage: "square.and.arrow.up") }
                }
                .disabled(exporting)
                Text("Or turn on Wi-Fi transfer in the Library tab and run: python ingest.py http://<phone>:8642/p/\(project.url.lastPathComponent).zip?k=<key>")
                    .font(.caption2).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .navigationTitle(manifest?.name ?? project.name)
        .toolbar {
            Button { newName = manifest?.name ?? ""; renaming = true } label: { Image(systemName: "pencil") }
        }
        .alert("Rename project", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { store.rename(project, to: newName); reload() }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear(perform: reload)
        .fullScreenCover(item: $capture, onDismiss: reload) { r in
            ProjectCaptureView(project: project, kind: r.kind).environmentObject(settings)
        }
        .sheet(item: Binding(get: { shareURL.map { ShareItem(url: $0) } }, set: { shareURL = $0?.url })) { s in
            ActivityView(items: [s.url])
        }
    }

    private func row(_ a: AssetEntry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(a.name).font(.body.weight(.medium))
                    if manifest?.anchor == a.id {
                        Text("ANCHOR").font(.caption2.bold()).padding(.horizontal, 5).background(.orange.opacity(0.7), in: Capsule())
                    }
                }
                Text(detail(a)).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if a.kind.isPosed {
                Image(systemName: a.relocalized || manifest?.anchor == a.id ? "checkmark.seal.fill" : "exclamationmark.triangle")
                    .foregroundStyle(a.relocalized || manifest?.anchor == a.id ? .green : .orange)
            }
        }
        .contextMenu {
            if a.kind == .room { Button("Use as project frame (anchor)") { store.setAnchor(project, asset: a.id); reload() } }
        }
    }

    private func detail(_ a: AssetEntry) -> String {
        let folder = project.url.appendingPathComponent("assets").appendingPathComponent(a.id)
        let size = ByteCountFormatter.string(fromByteCount: CaptureStore.folderSize(folder), countStyle: .file)
        var extra = ""
        if a.kind == .object,
           let d = try? Data(contentsOf: folder.appendingPathComponent("object.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let b = o["box"] as? [String: Any], let sz = b["size"] as? [Double], sz.count == 3 {
            extra = String(format: " · %.0f×%.0f×%.0f cm", sz[0] * 100, sz[2] * 100, sz[1] * 100)
        }
        if a.kind == .fixture,
           let d = try? Data(contentsOf: folder.appendingPathComponent("fixture.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let c = o["category"] as? String {
            extra = " · " + c
        }
        return size + extra + (a.kind.isPosed && !a.relocalized && manifest?.anchor != a.id ? " · not aligned" : "")
    }

    private func icon(_ k: AssetKind) -> String {
        switch k {
        case .room: return "cube.transparent"
        case .object: return "shippingbox"
        case .fixture: return "smoke"
        case .photos: return "photo.on.rectangle"
        case .material: return "square.grid.3x3.fill"
        case .reference: return "camera"
        case .rig: return "camera.aperture"
        }
    }

    private func reload() {
        manifest = store.reconcile(project)
        store.refresh()
    }
}

/// Where the project stands and what to capture next (room → objects → fixtures → materials → photos).
struct ProjectChecklist: View {
    let manifest: ProjectManifest?
    let capture: (AssetKind) -> Void

    private func count(_ k: AssetKind) -> Int { manifest?.assets.filter { $0.kind == k }.count ?? 0 }
    private var unaligned: Int { manifest?.assets.filter { $0.kind.isPosed && !$0.relocalized && $0.id != manifest?.anchor }.count ?? 0 }

    private var steps: [(AssetKind, String, Bool)] {
        [(.room, manifest?.anchor != nil ? "Room scanned (project frame set)" : "Scan the room (RoomPlan + LiDAR)", manifest?.anchor != nil),
         (.object, count(.object) == 0 ? "Scan the main objects (aim for each piece of furniture)" : "\(count(.object)) object\(count(.object) == 1 ? "" : "s") scanned", count(.object) >= 3),
         (.fixture, count(.fixture) == 0 ? "Mark fixtures: vents, outlets, switches, detectors" : "\(count(.fixture)) fixtures marked", count(.fixture) >= 3),
         (.material, count(.material) == 0 ? "Sample each material (floor, walls, wood)" : "\(count(.material)) material sample\(count(.material) == 1 ? "" : "s")", count(.material) >= 2),
         (.photos, count(.photos) == 0 ? "Placement / reference photos" : "\(count(.photos)) photo sets", count(.photos) >= 1)]
    }

    var body: some View {
        let s = steps
        let done = s.filter(\.2).count
        let nextIdx = s.firstIndex { !$0.2 }
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ProgressView(value: Double(done), total: Double(s.count)).tint(done == s.count ? .green : .blue)
                Text("\(done)/\(s.count)").font(.caption.monospacedDigit())
            }
            ForEach(Array(s.enumerated()), id: \.offset) { i, st in
                let isNext = i == nextIdx
                Button { capture(st.0) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: st.2 ? "checkmark.circle.fill" : isNext ? "arrow.right.circle.fill" : "circle")
                            .foregroundStyle(st.2 ? .green : isNext ? .blue : .secondary)
                        Text(st.1).font(.callout).foregroundStyle(st.2 ? .secondary : .primary)
                        Spacer()
                        if isNext { Text("Next").font(.caption.bold()).foregroundStyle(.blue) }
                    }
                }
                .buttonStyle(.plain)
            }
            if unaligned > 0 {
                Label("\(unaligned) asset\(unaligned == 1 ? "" : "s") not aligned to the room: the PC will try to register them", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

/// Project row: name, anchor state, and a count chip per asset kind.
struct ProjectCard: View {
    let project: ProjectItem
    var body: some View {
        let m = project.manifest
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(project.name).font(.headline)
                Spacer()
                if m?.anchor != nil {
                    Label("Room set", systemImage: "checkmark.seal.fill").font(.caption2).foregroundStyle(.green)
                } else {
                    Label("Scan room first", systemImage: "cube.transparent").font(.caption2).foregroundStyle(.orange)
                }
            }
            let kinds: [(AssetKind, String)] = [(.room, "cube.transparent"), (.object, "shippingbox"), (.fixture, "smoke"),
                                                (.material, "square.grid.3x3.fill"), (.photos, "photo.on.rectangle")]
            HStack(spacing: 10) {
                ForEach(kinds, id: \.0) { k, icon in
                    let n = m?.assets.filter { $0.kind == k }.count ?? 0
                    HStack(spacing: 3) {
                        Image(systemName: icon).font(.caption2)
                        Text("\(n)").font(.caption.monospacedDigit())
                    }
                    .foregroundStyle(n > 0 ? .primary : .tertiary)
                }
                Spacer()
                if let c = m?.created { Text(String(c.prefix(10))).font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .padding(.vertical, 2)
    }
}
