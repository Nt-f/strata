import SceneKit
import SwiftUI
import UIKit

/// One AR still, its camera, and the 3D layers rendered from exactly that camera, blended with a slider:
/// shows how well the poses line up and what the Gaussian preview looks like from a real viewpoint.
struct PosedStill {
    let url: URL
    let pose: [Double]          // camera→world, row-major
    let K: [Double]             // fx fy cx cy, in pixels of w×h
    let w: Int, h: Int

    static func load(_ folder: URL) -> [PosedStill] {
        let d = folder.appendingPathComponent("stills")
        guard let text = try? String(contentsOf: d.appendingPathComponent("stills.jsonl"), encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { line in
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let file = o["file"] as? String, let pose = o["pose"] as? [Double], pose.count == 16,
                  let K = o["K"] as? [Double], K.count >= 4, let w = o["w"] as? Int, let h = o["h"] as? Int else { return nil }
            let u = d.appendingPathComponent(file)
            guard FileManager.default.fileExists(atPath: u.path) else { return nil }
            return PosedStill(url: u, pose: pose, K: K, w: w, h: h)
        }
    }

    var transform: simd_float4x4 {
        let p = pose.map(Float.init)
        return simd_float4x4(columns: (SIMD4(p[0], p[4], p[8], p[12]), SIMD4(p[1], p[5], p[9], p[13]),
                                       SIMD4(p[2], p[6], p[10], p[14]), SIMD4(p[3], p[7], p[11], p[15])))
    }

    /// OpenGL-style projection from the pinhole intrinsics (camera looks down −Z, +Y up; image +y down).
    func projection(near n: Float = 0.02, far f: Float = 60) -> simd_float4x4 {
        let W = Float(w), H = Float(h)
        let fx = Float(K[0]), fy = Float(K[1]), cx = Float(K[2]), cy = Float(K[3])
        return simd_float4x4(rows: [SIMD4(2 * fx / W, 0, 1 - 2 * cx / W, 0),
                                    SIMD4(0, 2 * fy / H, 2 * cy / H - 1, 0),
                                    SIMD4(0, 0, -(f + n) / (f - n), -2 * f * n / (f - n)),
                                    SIMD4(0, 0, -1, 0)])
    }
}

enum CompareLayer: String, CaseIterable, Identifiable {
    case splat, mesh, room
    var id: String { rawValue }
    var title: String {
        switch self { case .splat: return "Gaussian preview"; case .mesh: return "LiDAR mesh"; case .room: return "Room model" }
    }
    func url(_ folder: URL) -> URL {
        switch self {
        case .splat: return SplatPreviewJob.output(folder)
        case .mesh: return folder.appendingPathComponent("mesh/mesh.ply")
        case .room: return folder.appendingPathComponent("room/room.usdz")
        }
    }
    static func available(_ folder: URL) -> [CompareLayer] {
        allCases.filter { FileManager.default.fileExists(atPath: $0.url(folder).path) }
    }
}

struct PhotoCompareScreen: View {
    let folder: URL
    @State private var stills: [PosedStill] = []
    @State private var index = 0
    @State private var layers: [CompareLayer] = []
    @State private var layer: CompareLayer = .splat
    @State private var mix = 0.5
    @State private var pointSize = 4.0
    @State private var turns = 0
    @State private var image: UIImage?

    var body: some View {
        VStack(spacing: 12) {
            if stills.isEmpty || layers.isEmpty {
                Spacer()
                Text(stills.isEmpty ? "No photos with camera positions in this capture."
                                    : "Nothing 3D to compare yet. Build the Gaussian preview first (Improve on this phone).")
                    .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                Spacer()
            } else {
                if layers.count > 1 {
                    Picker("Layer", selection: $layer) { ForEach(layers) { Text($0.title).tag($0) } }
                        .pickerStyle(.segmented).padding(.horizontal)
                }
                let s = stills[index]
                GeometryReader { geo in
                    let landscape = turns % 2 == 0
                    let aspect = landscape ? CGFloat(s.w) / CGFloat(s.h) : CGFloat(s.h) / CGFloat(s.w)
                    let box = fit(aspect, in: geo.size)
                    ZStack {
                        if let image { Image(uiImage: image).resizable() } else { Color.black; ProgressView() }
                        CompareSceneView(folder: folder, layer: layer, still: s, pointSize: pointSize)
                            .opacity(mix)
                            .allowsHitTesting(false)
                    }
                    .frame(width: landscape ? box.width : box.height, height: landscape ? box.height : box.width)
                    .rotationEffect(.degrees(Double(turns) * 90))
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                VStack(spacing: 8) {
                    HStack {
                        Text("Photo").font(.caption)
                        Slider(value: $mix, in: 0...1)
                        Text("3D").font(.caption)
                    }
                    if layer == .splat {
                        HStack {
                            Text("Splat size").font(.caption)
                            Slider(value: $pointSize, in: 1...14)
                        }
                    }
                    HStack {
                        Button { step(-1) } label: { Image(systemName: "chevron.left").frame(width: 44, height: 36) }
                            .disabled(index == 0)
                        Spacer()
                        Text("Photo \(index + 1) of \(stills.count)").font(.callout.monospacedDigit())
                        Spacer()
                        Button { step(1) } label: { Image(systemName: "chevron.right").frame(width: 44, height: 36) }
                            .disabled(index >= stills.count - 1)
                    }
                    .buttonStyle(.bordered)
                }
                .padding(.horizontal)
                Text("If the 3D sits off the photo the same way everywhere, the camera positions drifted.")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal)
            }
        }
        .padding(.vertical, 8)
        .navigationTitle("Compare with 3D")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button { turns = (turns + 1) % 4 } label: { Label("Rotate", systemImage: "rotate.right") }
        }
        .onAppear {
            let f = folder
            DispatchQueue.global(qos: .userInitiated).async {
                let s = PosedStill.load(f), l = CompareLayer.available(f)
                DispatchQueue.main.async {
                    stills = s; layers = l
                    if let first = l.first { layer = first }
                    turns = 1                      // ARKit images are landscape; most scans are held upright
                    loadImage()
                }
            }
        }
    }

    private func fit(_ aspect: CGFloat, in size: CGSize) -> CGSize {
        size.width / size.height > aspect ? CGSize(width: size.height * aspect, height: size.height)
                                          : CGSize(width: size.width, height: size.width / aspect)
    }

    private func step(_ d: Int) {
        index = max(0, min(stills.count - 1, index + d))
        loadImage()
    }

    private func loadImage() {
        guard stills.indices.contains(index) else { return }
        let u = stills[index].url
        image = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let i = UIImage(contentsOfFile: u.path)
            DispatchQueue.main.async { if stills.indices.contains(index), stills[index].url == u { image = i } }
        }
    }
}

/// Renders one layer from a still's camera. The frame is sized to the still's aspect, so the
/// intrinsics map straight onto the view.
struct CompareSceneView: UIViewRepresentable {
    let folder: URL
    let layer: CompareLayer
    let still: PosedStill
    let pointSize: Double

    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var loaded: CompareLayer?; let cam = SCNNode() }

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView()
        v.backgroundColor = .black
        v.allowsCameraControl = false
        v.autoenablesDefaultLighting = true
        v.antialiasingMode = .multisampling4X
        v.scene = SCNScene()
        context.coordinator.cam.camera = SCNCamera()
        v.scene?.rootNode.addChildNode(context.coordinator.cam)
        v.pointOfView = context.coordinator.cam
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        let c = context.coordinator
        c.cam.simdTransform = still.transform
        c.cam.camera?.projectionTransform = SCNMatrix4(still.projection())
        if c.loaded != layer {
            c.loaded = layer
            v.scene?.rootNode.childNode(withName: "layer", recursively: false)?.removeFromParentNode()
            let url = layer.url(folder), l = layer
            DispatchQueue.global(qos: .userInitiated).async {
                let node = CompareSceneView.node(l, url)
                DispatchQueue.main.async {
                    guard c.loaded == l, let node else { return }
                    node.name = "layer"
                    v.scene?.rootNode.addChildNode(node)
                    CompareSceneView.applyPointSize(v, pointSize)
                }
            }
        }
        CompareSceneView.applyPointSize(v, pointSize)
    }

    static func applyPointSize(_ v: SCNView, _ size: Double) {
        guard let el = v.scene?.rootNode.childNode(withName: "layer", recursively: false)?.geometry?.elements.first,
              el.primitiveType == .point else { return }
        el.pointSize = CGFloat(size)
        el.minimumPointScreenSpaceRadius = 1
        el.maximumPointScreenSpaceRadius = CGFloat(size * 2)
    }

    static func node(_ layer: CompareLayer, _ url: URL) -> SCNNode? {
        switch layer {
        case .splat:
            guard let (pts, cols) = SplatPointView.read(url) else { return nil }
            let src = SCNGeometrySource(vertices: pts)
            let cd = cols.withUnsafeBufferPointer { Data(buffer: $0) }
            let cs = SCNGeometrySource(data: cd, semantic: .color, vectorCount: cols.count, usesFloatComponents: true,
                                       componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
            let idx = (0..<UInt32(pts.count)).map { $0 }
            let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .point,
                                        primitiveCount: pts.count, bytesPerIndex: 4)
            let g = SCNGeometry(sources: [src, cs], elements: [el])
            let m = SCNMaterial(); m.lightingModel = .constant; g.materials = [m]
            return SCNNode(geometry: g)
        case .mesh:
            guard let g = PLYLoader.geometry(url) else { return nil }
            return SCNNode(geometry: g)
        case .room:
            guard let s = try? SCNScene(url: url) else { return nil }
            let n = SCNNode()
            for c in s.rootNode.childNodes { n.addChildNode(c) }
            return n
        }
    }
}
