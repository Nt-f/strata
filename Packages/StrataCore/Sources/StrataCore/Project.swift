import Foundation

/// What one asset in a project is (docs/FORMAT.md → Projects).
public enum AssetKind: String, Codable, CaseIterable, Sendable {
    case room, object, fixture, photos, material, reference, rig

    public var title: String {
        switch self {
        case .room: return "Room scan"
        case .object: return "Object"
        case .fixture: return "Fixture"
        case .photos: return "Placement photos"
        case .material: return "Material sample"
        case .reference: return "Reference photo"
        case .rig: return "Rig 0.5×+1×"
        }
    }

    /// Default display name stem for auto-numbering ("Object 3").
    public var stem: String {
        switch self {
        case .room: return "Room"
        case .object: return "Object"
        case .fixture: return "Fixture"
        case .photos: return "Photos"
        case .material: return "Material"
        case .reference: return "Reference"
        case .rig: return "Rig"
        }
    }

    /// Kinds recorded through ARKit (can relocalize into the project frame).
    public var isPosed: Bool { self != .reference && self != .rig }
}

public struct AssetEntry: Codable, Equatable, Sendable {
    public var id: String
    public var kind: AssetKind
    public var name: String
    public var created: String
    public var relocalized: Bool

    public init(id: String, kind: AssetKind, name: String, created: String, relocalized: Bool) {
        self.id = id; self.kind = kind; self.name = name; self.created = created; self.relocalized = relocalized
    }
}

/// project.json
public struct ProjectManifest: Codable, Equatable, Sendable {
    public var format = "strata-project"
    public var version = 1
    public var id: String
    public var name: String
    public var created: String
    public var anchor: String?
    public var assets: [AssetEntry]

    public init(id: String, name: String, created: String, anchor: String? = nil, assets: [AssetEntry] = []) {
        self.id = id; self.name = name; self.created = created; self.anchor = anchor; self.assets = assets
    }

    /// The next free auto-name for a kind or category stem: "Vent 1", "Vent 2"…
    public func nextName(stem: String) -> String {
        let taken = Set(assets.map { $0.name.lowercased() })
        var n = 1
        while taken.contains("\(stem) \(n)".lowercased()) { n += 1 }
        return "\(stem) \(n)"
    }

    /// A folder id for a new asset, unique within the project.
    public func newAssetId(name: String, date: Date) -> String {
        let base = Naming.sanitize(name).lowercased() + "_" + Naming.stamp(date)
        var id = base
        var n = 2
        let taken = Set(assets.map(\.id))
        while taken.contains(id) { id = "\(base)_\(n)"; n += 1 }
        return id
    }

    public func encoded() throws -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try e.encode(self)
    }
}

public enum Naming {
    /// Folder-safe: [A-Za-z0-9_-], runs of anything else → one "_", trimmed, max 40 chars.
    public static func sanitize(_ s: String) -> String {
        var out = ""
        var lastUnderscore = false
        for ch in s.unicodeScalars {
            let ok = (ch.value < 128) && (CharacterSet.alphanumerics.contains(ch) || ch == "-" || ch == "_")
            if ok { out.unicodeScalars.append(ch); lastUnderscore = ch == "_" }
            else if !lastUnderscore { out += "_"; lastUnderscore = true }
        }
        while out.hasPrefix("_") { out.removeFirst() }
        while out.hasSuffix("_") { out.removeLast() }
        if out.count > 40 { out = String(out.prefix(40)) }
        return out.isEmpty ? "untitled" : out
    }

    public static func stamp(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyyMMdd_HHmmss"
        return f.string(from: d)
    }

    public static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }
}
