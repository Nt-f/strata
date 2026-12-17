import ARKit
import Foundation
import StrataCore

/// One asset being recorded into a project (see docs/FORMAT.md → Projects).
struct AssetContext {
    let projectId: String
    let projectFolder: URL
    let id: String
    let kind: AssetKind
    var name: String
    let anchor: String?
    var relocalized: Bool
    var folder: URL { projectFolder.appendingPathComponent("assets", isDirectory: true).appendingPathComponent(id, isDirectory: true) }

    var jsonBlock: [String: Any] {
        var b: [String: Any] = ["id": projectId, "asset": id, "kind": kind.rawValue, "name": name,
                                "relocalized": relocalized]
        b["anchor"] = anchor ?? NSNull()
        b["session_to_project"] = relocalized || anchor == nil ? Pose.identity.m : NSNull()
        return b
    }
}

/// A project folder on disk.
struct ProjectItem: Identifiable, Hashable {
    let url: URL
    var id: URL { url }
    var manifest: ProjectManifest? {
        guard let d = try? Data(contentsOf: url.appendingPathComponent("project.json")) else { return nil }
        return try? JSONDecoder().decode(ProjectManifest.self, from: d)
    }
    var name: String { manifest?.name ?? url.lastPathComponent }
}

/// Documents/Projects/<project-id>/{project.json, assets/<asset-id>/…}
final class ProjectStore: ObservableObject {
    static let shared = ProjectStore()
    @Published private(set) var projects: [ProjectItem] = []
    private let lock = NSLock()

    let root: URL = {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let r = docs.appendingPathComponent("Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        return r
    }()

    func refresh() {
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey],
                                                                  options: [.skipsHiddenFiles])) ?? []
        let list = urls.filter { $0.hasDirectoryPath }.map { ProjectItem(url: $0) }
            .sorted { ($0.manifest?.created ?? "") > ($1.manifest?.created ?? "") }
        DispatchQueue.main.async { self.projects = list }
    }

    @discardableResult
    func create(name: String) throws -> ProjectItem {
        let now = Date()
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = clean.isEmpty ? "Project" : clean
        var id = Naming.sanitize(display) + "_" + Naming.stamp(now)
        var n = 2
        while FileManager.default.fileExists(atPath: root.appendingPathComponent(id).path) { id = Naming.sanitize(display) + "_" + Naming.stamp(now) + "_\(n)"; n += 1 }
        let url = root.appendingPathComponent(id, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("assets"), withIntermediateDirectories: true)
        let m = ProjectManifest(id: id, name: display, created: Naming.iso(now))
        try m.encoded().write(to: url.appendingPathComponent("project.json"), options: .atomic)
        refresh()
        return ProjectItem(url: url)
    }

    func rename(_ p: ProjectItem, to name: String) {
        guard var m = p.manifest else { return }
        m.name = name
        try? m.encoded().write(to: p.url.appendingPathComponent("project.json"), options: .atomic)
        refresh()
    }

    func delete(_ p: ProjectItem) {
        try? FileManager.default.removeItem(at: p.url)
        refresh()
    }

    /// A fresh asset context (folder not yet created; the recorder creates it on start).
    func newAsset(in p: ProjectItem, kind: AssetKind, name: String) -> AssetContext? {
        lock.lock(); defer { lock.unlock() }
        guard let m = reconcile(p) else {
            Diagnostics.log("project \(p.url.lastPathComponent): project.json unreadable; new \(kind.rawValue) can't be added")
            return nil
        }
        var taken = Set(m.assets.map(\.id))
        let assetsDir = p.url.appendingPathComponent("assets")
        for u in (try? FileManager.default.contentsOfDirectory(atPath: assetsDir.path)) ?? [] { taken.insert(u) }
        var id = Naming.sanitize(name).lowercased() + "_" + Naming.stamp(Date())
        var n = 2
        while taken.contains(id) { id = Naming.sanitize(name).lowercased() + "_" + Naming.stamp(Date()) + "_\(n)"; n += 1 }
        let anchor = kind.isPosed ? m.anchor : nil
        return AssetContext(projectId: m.id, projectFolder: p.url, id: id, kind: kind, name: name, anchor: anchor,
                            relocalized: false)
    }

    /// The next auto-name ("Object 3", "Vent 2") for a stem.
    func nextName(in p: ProjectItem, stem: String) -> String {
        reconcile(p)?.nextName(stem: stem) ?? stem
    }

    /// The anchor's ARWorldMap, if the project has one.
    func anchorMap(for p: ProjectItem) -> (id: String, map: ARWorldMap)? {
        guard let m = reconcile(p), let a = m.anchor else { return nil }
        let u = p.url.appendingPathComponent("assets").appendingPathComponent(a).appendingPathComponent("worldmap.arworldmap")
        guard let d = try? Data(contentsOf: u),
              let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: d) else { return nil }
        return (a, map)
    }

    /// Rebuilds project.json from the asset folders (each asset's capture.json is the truth) and
    /// picks the anchor: the oldest room asset that saved a world map.
    @discardableResult
    func reconcile(_ p: ProjectItem) -> ProjectManifest? {
        var m: ProjectManifest
        if let pm = p.manifest {
            m = pm
        } else {
            // project.json missing or unreadable: rebuild it from the folders rather than lock the project
            guard FileManager.default.fileExists(atPath: p.url.appendingPathComponent("assets").path) else { return nil }
            let raw = (try? Data(contentsOf: p.url.appendingPathComponent("project.json")))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            m = ProjectManifest(id: raw?["id"] as? String ?? p.url.lastPathComponent,
                                name: raw?["name"] as? String ?? p.url.lastPathComponent,
                                created: raw?["created"] as? String ?? "",
                                anchor: raw?["anchor"] as? String)
            Diagnostics.log("project \(p.url.lastPathComponent): project.json unreadable; rebuilt from the asset folders")
        }
        let dir = p.url.appendingPathComponent("assets")
        let folders = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? []).filter(\.hasDirectoryPath)
        var assets: [AssetEntry] = []
        for f in folders {
            guard let d = try? Data(contentsOf: f.appendingPathComponent("capture.json")),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
                Diagnostics.log("project \(m.id): asset folder \(f.lastPathComponent) has no readable capture.json; not listed")
                continue
            }
            if let pb = o["project"] as? [String: Any], let kind = AssetKind(rawValue: pb["kind"] as? String ?? "") {
                assets.append(AssetEntry(id: f.lastPathComponent, kind: kind, name: pb["name"] as? String ?? f.lastPathComponent,
                                         created: o["started"] as? String ?? "", relocalized: pb["relocalized"] as? Bool ?? false))
                continue
            }
            // a capture that landed in this project's folder without its project block (an interrupted
            // save, an older build): list it anyway instead of letting it silently disappear, and repair it
            guard let kind = Self.inferKind(f, o) else {
                Diagnostics.log("project \(m.id): can't tell what \(f.lastPathComponent) is; not listed")
                continue
            }
            let name = (o["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? f.lastPathComponent
            let ctx = AssetContext(projectId: m.id, projectFolder: p.url, id: f.lastPathComponent, kind: kind, name: name,
                                   anchor: kind.isPosed ? m.anchor : nil, relocalized: false)
            edit(f.appendingPathComponent("capture.json")) { $0["project"] = ctx.jsonBlock }
            Diagnostics.log("project \(m.id): repaired \(f.lastPathComponent) (no project block; inferred \(kind.rawValue))")
            assets.append(AssetEntry(id: f.lastPathComponent, kind: kind, name: name, created: o["started"] as? String ?? "",
                                     relocalized: false))
        }
        assets.sort { $0.id < $1.id }
        assets.sort { $0.created < $1.created }
        m.assets = assets
        if let a = m.anchor, !assets.contains(where: { $0.id == a }) { m.anchor = nil }
        if m.anchor == nil {
            m.anchor = assets.first { $0.kind == .room &&
                FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.id).appendingPathComponent("worldmap.arworldmap").path) }?.id
        }
        if m != p.manifest {
            do { try m.encoded().write(to: p.url.appendingPathComponent("project.json"), options: .atomic) } catch {
                Diagnostics.log("project \(m.id): writing project.json failed: \(error.localizedDescription)")
            }
        }
        return m
    }

    /// What a capture folder is, from the recorder profile or the files it holds.
    static func inferKind(_ f: URL, _ o: [String: Any]) -> AssetKind? {
        let fm = FileManager.default
        func has(_ n: String) -> Bool { fm.fileExists(atPath: f.appendingPathComponent(n).path) }
        if has("material.json") { return .material }
        if has("object.json") { return .object }
        if has("fixture.json") { return .fixture }
        if let prof = o["profile"] as? String, let k = AssetKind(rawValue: prof) { return k }
        if has("rig") { return .rig }
        if has("pro") { return .reference }
        if has("room/room.json") || has("worldmap.arworldmap") { return .room }
        if has("stills") { return .photos }
        return nil
    }

    func setAnchor(_ p: ProjectItem, asset: String) {
        guard var m = reconcile(p) else { return }
        m.anchor = asset
        try? m.encoded().write(to: p.url.appendingPathComponent("project.json"), options: .atomic)
        refresh()
    }

    /// Renames an asset: its display name lives in capture.json (and a material's label in material.json).
    func renameAsset(_ p: ProjectItem, id: String, to name: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        let folder = p.url.appendingPathComponent("assets").appendingPathComponent(id)
        edit(folder.appendingPathComponent("capture.json")) { o in
            o["name"] = clean
            if var pb = o["project"] as? [String: Any] { pb["name"] = clean; o["project"] = pb }
        }
        edit(folder.appendingPathComponent("material.json")) { o in o["label"] = clean }
        reconcile(p)
        refresh()
    }

    private func edit(_ u: URL, _ change: (inout [String: Any]) -> Void) {
        guard let d = try? Data(contentsOf: u), var o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] else { return }
        change(&o)
        if let out = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: u, options: .atomic)
        }
    }

    func deleteAsset(_ p: ProjectItem, id: String) {
        let u = p.url.appendingPathComponent("assets").appendingPathComponent(id)
        do {
            try FileManager.default.removeItem(at: u)
            Diagnostics.log("project: deleted asset \(id)")
        } catch {
            Diagnostics.log("project: delete \(id) failed: \(error.localizedDescription)")
        }
        reconcile(p)
        refresh()
    }

    func exportZip(_ p: ProjectItem, progress: @escaping (Double) -> Void) throws -> URL {
        reconcile(p)
        let dst = CaptureStore.shared.exportsDir.appendingPathComponent(p.url.lastPathComponent + ".zip")
        try? FileManager.default.removeItem(at: dst)
        let sink = try FileSink(url: dst)
        defer { try? sink.close() }
        try CaptureStore.writeZip(of: p.url, to: sink, progress: progress)
        return dst
    }
}
