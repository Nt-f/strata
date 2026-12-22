import StrataCore
import SwiftUI

/// Projects tab: your projects (one per room), plus quick captures that don't belong to one.
struct ProjectsScreen: View {
    @ObservedObject private var store = ProjectStore.shared
    @State private var path: [ProjectItem] = []
    @State private var naming = false
    @State private var newName = ""
    @State private var capture: CaptureTarget?
    @State private var pendingDelete: ProjectItem?

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if store.projects.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Rebuild a room").font(.title2.bold())
                            Text("Make a project for each room. Inside it you scan the room first, then the objects, fixtures and materials in it. Everything lines up automatically.")
                                .font(.callout).foregroundStyle(.secondary)
                            BigButton(title: "New project", systemImage: "plus") { naming = true }
                        }
                        .padding(.vertical, 6)
                    }
                } else {
                    Section("Projects") {
                        ForEach(store.projects) { p in
                            NavigationLink(value: p) { ProjectRow(project: p) }
                                .swipeActions {
                                    Button("Delete", role: .destructive) { pendingDelete = p }
                                }
                        }
                    }
                }
                Section {
                    quickRow("Quick scan", "Video + LiDAR + automatic photos", "viewfinder") { capture = .ar(nil, nil) }
                    quickRow("Pro photos", "48 MP / ProRAW, any lens", "camera") { capture = .pro(nil) }
                    quickRow("Dual-camera video", "1× and 0.5× at once (experimental)", "camera.aperture") { capture = .rig(nil) }
                    quickRow("Osmo 360", "Control a DJI Osmo 360 by Bluetooth (experimental)", "pano") { capture = .osmo(nil) }
                } header: {
                    Text("Quick capture")
                } footer: {
                    Text("Not part of a project. These are saved to the Library.")
                }
            }
            .navigationTitle("Projects")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { naming = true } label: { Label("New project", systemImage: "plus") }
                }
            }
            .navigationDestination(for: ProjectItem.self) { ProjectScreen(project: $0) }
            .onAppear { store.refresh() }
            .alert("New project", isPresented: $naming) {
                TextField("e.g. Bedroom", text: $newName)
                Button("Create", action: create)
                Button("Cancel", role: .cancel) { newName = "" }
            } message: {
                Text("One project per room.")
            }
            .confirmationDialog("Delete \(pendingDelete?.name ?? "project")?", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete project and all its captures", role: .destructive) {
                    if let p = pendingDelete { store.delete(p) }
                    pendingDelete = nil
                }
            }
            .fullScreenCover(item: $capture, onDismiss: { CaptureStore.shared.refresh() }) { CaptureScreen(target: $0) }
        }
    }

    private func create() {
        let n = newName.trimmingCharacters(in: .whitespaces)
        newName = ""
        guard let p = try? store.create(name: n.isEmpty ? "Room" : n) else { return }
        path = [p]
    }

    private func quickRow(_ title: String, _ detail: String, _ icon: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.title3).frame(width: 30).foregroundStyle(.blue)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    Text(detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right").font(.caption.bold()).foregroundStyle(.tertiary)
            }
        }
    }
}

/// Project row: name and what's in it (or what to do first).
struct ProjectRow: View {
    let project: ProjectItem
    var body: some View {
        let m = project.manifest
        VStack(alignment: .leading, spacing: 4) {
            Text(project.name).font(.headline)
            if m?.anchor == nil {
                Text("Next: scan the room").font(.caption.weight(.semibold)).foregroundStyle(.orange)
            } else {
                Text(summary(m)).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func summary(_ m: ProjectManifest?) -> String {
        guard let m else { return "" }
        let order: [AssetKind] = [.room, .object, .fixture, .material, .photos, .reference, .rig]
        let parts = order.compactMap { k -> String? in
            let n = m.assets.filter { $0.kind == k }.count
            return n == 0 ? nil : "\(n) \(k.label.lowercased())"
        }
        return parts.isEmpty ? "Empty" : parts.joined(separator: " · ")
    }
}

/// One project: what's been captured, grouped by kind, each group with its own add button.
struct ProjectScreen: View {
    let project: ProjectItem
    @ObservedObject private var store = ProjectStore.shared
    @State private var manifest: ProjectManifest?
    @State private var capture: CaptureTarget?
    @State private var renaming: String?          // "" = the project, otherwise an asset id
    @State private var nameText = ""
    @State private var deleting: AssetEntry?
    @State private var exporting = false
    @State private var progress = 0.0
    @State private var shareURL: URL?

    private let main: [AssetKind] = [.room, .object, .fixture, .material, .photos]

    var body: some View {
        List {
            if manifest?.anchor == nil {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Label("Start with the room", systemImage: AssetKind.room.icon).font(.title3.bold())
                        Text(AssetKind.room.explanation).font(.callout).foregroundStyle(.secondary)
                        BigButton(title: "Scan the room", systemImage: "record.circle", color: .red) { capture = .ar(project, .room) }
                    }
                    .padding(.vertical, 6)
                }
            }
            ForEach(main, id: \.self) { kind in
                let list = assets(kind)
                if kind != .room || !list.isEmpty || manifest?.anchor != nil {
                    Section {
                        ForEach(list, id: \.id) { a in assetLink(a) }
                        Button { capture = .ar(project, kind) } label: {
                            Label(list.isEmpty ? kind.addTitle : "Add another", systemImage: "plus.circle.fill")
                        }
                    } header: {
                        Label(kind.label, systemImage: kind.icon)
                    } footer: {
                        if list.isEmpty { Text(kind.explanation) }
                    }
                }
            }
            Section {
                Button { capture = .osmo(project) } label: { Label("Take Osmo 360 photos", systemImage: "pano") }
            } header: {
                Text("360° camera")
            } footer: {
                Text("Experimental. Controls a DJI Osmo 360 over Bluetooth and saves where the phone was for each photo. The 360° photos stay on the camera; these sessions are listed under Placement photos.")
            }
            Section {
                ForEach(assets(.reference) + assets(.rig), id: \.id) { a in assetLink(a) }
                Button { capture = .pro(project) } label: { Label(AssetKind.reference.addTitle, systemImage: AssetKind.reference.icon) }
                Button { capture = .rig(project) } label: { Label(AssetKind.rig.addTitle, systemImage: AssetKind.rig.icon) }
            } header: {
                Text("Camera only (extra)")
            } footer: {
                Text("Optional extra photos and video without position tracking.")
            }
            Section {
                Button {
                    exporting = true
                    progress = 0
                    DispatchQueue.global(qos: .userInitiated).async {
                        let u = try? store.exportZip(project) { p in DispatchQueue.main.async { progress = p } }
                        DispatchQueue.main.async { exporting = false; shareURL = u }
                    }
                } label: {
                    if exporting { ProgressView(value: progress) { Text("Packing ZIP…") } } else { Label("Share project as ZIP", systemImage: "square.and.arrow.up") }
                }
                .disabled(exporting)
                NavigationLink { TransferScreen(projectFolder: project.url.lastPathComponent) } label: {
                    Label("Send over Wi-Fi", systemImage: "wifi")
                }
            } header: {
                Text("Send to PC")
            }
        }
        .navigationTitle(manifest?.name ?? project.name)
        .toolbar {
            Button { nameText = manifest?.name ?? project.name; renaming = "" } label: { Label("Rename project", systemImage: "pencil") }
        }
        .onAppear(perform: reload)
        .alert(renaming == "" ? "Rename project" : "Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $nameText)
            Button("Save") {
                if let r = renaming {
                    if r.isEmpty { store.rename(project, to: nameText) } else { store.renameAsset(project, id: r, to: nameText) }
                }
                renaming = nil
                reload()
            }
            Button("Cancel", role: .cancel) { renaming = nil }
        }
        .confirmationDialog("Delete \(deleting?.name ?? "")?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                if let a = deleting { store.deleteAsset(project, id: a.id) }
                deleting = nil
                reload()
            }
        }
        .fullScreenCover(item: $capture, onDismiss: reload) { CaptureScreen(target: $0) }
        .sheet(item: Binding(get: { shareURL.map(ShareItem.init) }, set: { shareURL = $0?.url })) { s in
            ActivityView(items: [s.url])
        }
    }

    private func assets(_ k: AssetKind) -> [AssetEntry] { (manifest?.assets ?? []).filter { $0.kind == k } }

    private func folder(_ a: AssetEntry) -> URL { project.url.appendingPathComponent("assets").appendingPathComponent(a.id) }

    private func assetLink(_ a: AssetEntry) -> some View {
        NavigationLink {
            AssetScreen(folder: folder(a), name: a.name, kind: a.kind, onRename: { n in store.renameAsset(project, id: a.id, to: n); reload() },
                        onDelete: { store.deleteAsset(project, id: a.id); reload() })
        } label: {
            AssetRow(entry: a, folder: folder(a), isAnchor: manifest?.anchor == a.id)
        }
        .swipeActions {
            Button("Delete", role: .destructive) { deleting = a }
            Button("Rename") { nameText = a.name; renaming = a.id }.tint(.blue)
        }
        .contextMenu {
            Button("Rename") { nameText = a.name; renaming = a.id }
            if a.kind == .room, manifest?.anchor != a.id {
                Button("Line everything up to this scan") { store.setAnchor(project, asset: a.id); reload() }
            }
            Button("Delete", role: .destructive) { deleting = a }
        }
    }

    private func reload() {
        manifest = store.reconcile(project)
        store.refresh()
    }
}

/// Asset row: name, one line of detail, and a warning when it isn't lined up with the room.
struct AssetRow: View {
    let entry: AssetEntry
    let folder: URL
    let isAnchor: Bool

    var body: some View {
        let unaligned = entry.kind.isPosed && !entry.relocalized && !isAnchor
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.name).font(.body.weight(.medium))
            HStack(spacing: 6) {
                if isAnchor { Text("Room frame").foregroundStyle(.green) }
                if !detail.isEmpty { Text(detail) }
                if unaligned { Label("Not lined up with the room", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var detail: String {
        if entry.kind == .object,
           let d = try? Data(contentsOf: folder.appendingPathComponent("object.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let b = o["box"] as? [String: Any], let sz = b["size"] as? [Double], sz.count == 3 {
            return String(format: "%.0f × %.0f × %.0f cm", sz[0] * 100, sz[2] * 100, sz[1] * 100)
        }
        if entry.kind == .fixture,
           let d = try? Data(contentsOf: folder.appendingPathComponent("fixture.json")),
           let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let c = o["category"] as? String {
            return c.capitalized
        }
        return ""
    }
}

/// Wi-Fi transfer: the phone serves its captures; open the address on the PC or pass it to ingest.py.
struct TransferScreen: View {
    var projectFolder: String? = nil
    @ObservedObject private var server = TransferServer.shared

    var body: some View {
        List {
            Section {
                Toggle(isOn: Binding(get: { server.running }, set: { $0 ? server.start() : server.stop() })) {
                    Label("Wi-Fi transfer", systemImage: "wifi")
                }
            } footer: {
                Text("Phone and PC must be on the same Wi-Fi. Keep this screen open while transferring.")
            }
            if server.running {
                Section("On the PC, open") {
                    Text(server.url).font(.callout.monospaced()).textSelection(.enabled)
                }
                if let p = projectFolder {
                    Section("Or run") {
                        Text("python pipeline/ingest.py '\(downloadURL(p))' -o out/\(p)")
                            .font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            if !server.activity.isEmpty {
                Section("Activity") { Text(server.activity).font(.caption) }
            }
        }
        .navigationTitle("Send over Wi-Fi")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// http://ip:port/p/<project>.zip?k=KEY, derived from the server's root address.
    private func downloadURL(_ folder: String) -> String {
        let base = server.url.components(separatedBy: "/?").first ?? server.url
        return "\(base)/p/\(folder).zip?k=\(server.key)"
    }
}
