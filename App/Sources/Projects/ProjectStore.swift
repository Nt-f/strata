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
        guard let m = reconcile(p) else { return nil }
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
        guard var m = p.manifest else { return nil }
        let dir = p.url.appendingPathComponent("assets")
        let folders = ((try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil,
                                                                     options: [.skipsHiddenFiles])) ?? []).filter(\.hasDirectoryPath)
        var assets: [AssetEntry] = []
        for f in folders {
            guard let d = try? Data(contentsOf: f.appendingPathComponent("capture.json")),
                  let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let pb = o["project"] as? [String: Any],
                  let kind = AssetKind(rawValue: pb["kind"] as? String ?? "") else { continue }
            assets.append(AssetEntry(id: f.lastPathComponent, kind: kind, name: pb["name"] as? String ?? f.lastPathComponent,
                                     created: o["started"] as? String ?? "", relocalized: pb["relocalized"] as? Bool ?? false))
        }
        assets.sort { $0.id < $1.id }
        assets.sort { $0.created < $1.created }
        m.assets = assets
        if let a = m.anchor, !assets.contains(where: { $0.id == a }) { m.anchor = nil }
        if m.anchor == nil {
            m.anchor = assets.first { $0.kind == .room &&
                FileManager.default.fileExists(atPath: dir.appendingPathComponent($0.id).appendingPathComponent("worldmap.arworldmap").path) }?.id
        }
        if m != p.manifest { try? m.encoded().write(to: p.url.appendingPathComponent("project.json"), options: .atomic) }
        return m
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
        try? FileManager.default.removeItem(at: p.url.appendingPathComponent("assets").appendingPathComponent(id))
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
