import ARKit
import QuickLook
import SceneKit
import SwiftUI

/// Loads what an asset has to look at in 3D: RoomPlan model, object scan / Object Capture model, the raw
/// LiDAR mesh (PLY), with a picker between them.
enum ModelSource: String, CaseIterable, Identifiable {
    case room, objectCapture, objectScan, lidarMesh
    var id: String { rawValue }
    var title: String {
        switch self {
        case .room: return "Room model"
        case .objectCapture: return "Detailed model"
        case .objectScan: return "Object mesh"
        case .lidarMesh: return "LiDAR mesh"
        }
    }
    func url(_ folder: URL) -> URL {
        switch self {
        case .room: return folder.appendingPathComponent("room/room.usdz")
        case .objectCapture: return folder.appendingPathComponent("object/model_oc.usdz")
        case .objectScan: return folder.appendingPathComponent("object/scan.usdz")
        case .lidarMesh: return folder.appendingPathComponent("mesh/mesh.ply")
        }
    }
    static func available(_ folder: URL) -> [ModelSource] {
        allCases.filter { FileManager.default.fileExists(atPath: $0.url(folder).path) }
    }
}

enum PLYLoader {
    /// Binary little-endian PLY with float xyz vertices and uchar/int triangle lists (MeshExporter / ObjectMesh).
    static func geometry(_ url: URL, maxFaces: Int = 1_500_000) -> SCNGeometry? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let end = data.range(of: Data("end_header\n".utf8)) else { return nil }
        let header = String(decoding: data[..<end.lowerBound], as: UTF8.self)
        var nv = 0, nf = 0
        for l in header.split(separator: "\n") {
            let p = l.split(separator: " ")
            if p.count == 3, p[0] == "element", p[1] == "vertex" { nv = Int(p[2]) ?? 0 }
            if p.count == 3, p[0] == "element", p[1] == "face" { nf = Int(p[2]) ?? 0 }
        }
        let vStart = end.upperBound
        let fStart = vStart + nv * 12
        guard nv > 0, data.count >= fStart + nf * 13 else { return nil }
        var verts = [SCNVector3](); verts.reserveCapacity(nv)
        var idx = [UInt32](); idx.reserveCapacity(min(nf, maxFaces) * 3)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for i in 0..<nv {
                let o = vStart + i * 12
                verts.append(SCNVector3(raw.loadUnaligned(fromByteOffset: o, as: Float.self),
                                        raw.loadUnaligned(fromByteOffset: o + 4, as: Float.self),
                                        raw.loadUnaligned(fromByteOffset: o + 8, as: Float.self)))
            }
            for f in 0..<min(nf, maxFaces) {
                let o = fStart + f * 13 + 1
                for j in 0..<3 { idx.append(UInt32(bitPattern: raw.loadUnaligned(fromByteOffset: o + j * 4, as: Int32.self))) }
            }
        }
        let el = SCNGeometryElement(indices: idx, primitiveType: .triangles)
        let g = SCNGeometry(sources: [SCNGeometrySource(vertices: verts)], elements: [el])
        let m = SCNMaterial()
        m.diffuse.contents = UIColor(white: 0.82, alpha: 1)
        m.lightingModel = .physicallyBased
        m.isDoubleSided = true
        g.materials = [m]
        return g
    }
}

/// SceneKit viewer: orbit / zoom, auto-framed, with a floor grid hint.
struct ModelSceneView: UIViewRepresentable {
    let url: URL
    var zUpMillimetres = false

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .black
        v.allowsCameraControl = true
        v.autoenablesDefaultLighting = true
        v.antialiasingMode = .multisampling4X
        load(into: v)
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        if context.coordinator.loaded != url { load(into: v) }
    }

    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var loaded: URL? }

    private func load(into v: SCNView) {
        let scene = SCNScene()
        let u = url
        DispatchQueue.global(qos: .userInitiated).async {
            var node: SCNNode?
            if u.pathExtension.lowercased() == "ply" {
                if let g = PLYLoader.geometry(u) { node = SCNNode(geometry: g) }
            } else if let s = try? SCNScene(url: u) {
                let n = SCNNode()
                for c in s.rootNode.childNodes { n.addChildNode(c) }
                node = n
            }
            DispatchQueue.main.async {
                if let node { scene.rootNode.addChildNode(node) }
                v.scene = scene
                v.pointOfView = nil
                let (lo, hi) = scene.rootNode.boundingBox
                let c = SCNVector3((lo.x + hi.x) / 2, (lo.y + hi.y) / 2, (lo.z + hi.z) / 2)
                let r = max(0.2, simd_length(SIMD3<Float>(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z)) / 2)
                let cam = SCNNode()
                cam.camera = SCNCamera()
                cam.camera?.zNear = Double(r) * 0.01
                cam.camera?.zFar = Double(r) * 20
                cam.position = SCNVector3(c.x + r * 1.2, c.y + r * 0.9, c.z + r * 1.6)
                cam.look(at: c)
                scene.rootNode.addChildNode(cam)
                v.pointOfView = cam
                ModelSceneView.turntable(v, around: c, zUp: zUpMillimetres)
            }
        }
    }
}

extension ModelSceneView {
    /// Drag spins the model around its centre like a turntable (up stays up; no rolling over),
    /// pinch zooms, two fingers pan.
    static func turntable(_ v: SCNView, around c: SCNVector3, zUp: Bool = false) {
        let cc = v.defaultCameraController
        cc.interactionMode = .orbitTurntable
        cc.worldUp = zUp ? SCNVector3(0, 0, 1) : SCNVector3(0, 1, 0)
        cc.target = c
        cc.inertiaEnabled = true
        cc.automaticTarget = false
    }
}

/// AR Quick Look for USDZ files ("View in your room").
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> QLPreviewController {
        let c = QLPreviewController()
        c.dataSource = context.coordinator
        return c
    }
    func updateUIViewController(_ c: QLPreviewController, context: Context) {}
    func makeCoordinator() -> Coord { Coord(url) }
    final class Coord: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(_ u: URL) { url = u }
        func numberOfPreviewItems(in c: QLPreviewController) -> Int { 1 }
        func previewController(_ c: QLPreviewController, previewItemAt i: Int) -> QLPreviewItem {
            ARQuickLookPreviewItem(fileAt: url)
        }
    }
}
