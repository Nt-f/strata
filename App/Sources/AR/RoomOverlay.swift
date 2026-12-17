import ARKit
import RoomPlan
import SceneKit
import SwiftUI

/// Live RoomPlan model drawn in AR (walls, doors, windows, openings as tinted panels; furniture as
/// wireframe boxes) plus a top-down minimap. Colours are listed in `Legend`.
final class RoomOverlay: ObservableObject {
    struct Seg { var a: CGPoint; var b: CGPoint; var kind: String }
    struct Box { var corners: [CGPoint] }
    @Published private(set) var segments: [Seg] = []
    @Published private(set) var boxes: [Box] = []
    @Published var visible = true { didSet { node.isHidden = !visible } }
    let node = SCNNode()

    static let colors: [String: UIColor] = [
        "wall": .systemBlue, "door": .systemOrange, "window": .systemCyan, "opening": .systemPurple,
        "floor": .systemGray, "object": .white,
    ]

    // nodes reused per RoomPlan identifier; geometry rebuilt only when the size changes
    private var nodes: [UUID: (node: SCNNode, key: String)] = [:]
    private var pending: CapturedRoom?
    private var scheduled = false
    private var lastBuild = Date.distantPast
    private static var labelCache: [String: UIImage] = [:]

    func clear() {
        node.childNodes.forEach { $0.removeFromParentNode() }
        nodes = [:]; pending = nil
        segments = []; boxes = []
    }

    /// RoomPlan calls this many times a second; the scene is rebuilt at most ~3 times a second.
    func update(_ room: CapturedRoom) {
        let go = { [self] in
            pending = room
            guard !scheduled else { return }
            scheduled = true
            let wait = max(0, 0.33 - Date().timeIntervalSince(lastBuild))
            DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [self] in
                scheduled = false
                lastBuild = Date()
                if let r = pending { pending = nil; build(r) }
            }
        }
        if Thread.isMainThread { go() } else { DispatchQueue.main.async(execute: go) }
    }

    private func build(_ room: CapturedRoom) {
        var seen = Set<UUID>()
        var segs: [Seg] = []
        func surface(_ s: CapturedRoom.Surface, _ kind: String) {
            seen.insert(s.identifier)
            let d = s.dimensions
            let key = String(format: "%@ %.2f %.2f", kind, d.x, d.y)
            let n = reuse(s.identifier, key) { Self.panelNode(kind: kind, width: d.x, height: d.y) }
            n.simdTransform = s.transform
            let t = s.transform
            let c = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let x = simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z) * (d.x / 2)
            segs.append(Seg(a: CGPoint(x: CGFloat(c.x - x.x), y: CGFloat(c.z - x.z)),
                            b: CGPoint(x: CGFloat(c.x + x.x), y: CGFloat(c.z + x.z)), kind: kind))
        }
        room.walls.forEach { surface($0, "wall") }
        room.doors.forEach { surface($0, "door") }
        room.windows.forEach { surface($0, "window") }
        room.openings.forEach { surface($0, "opening") }
        for f in room.floors where f.polygonCorners.count >= 3 {
            seen.insert(f.identifier)
            let key = "floor " + f.polygonCorners.map { String(format: "%.2f,%.2f", $0.x, $0.y) }.joined(separator: " ")
            let n = reuse(f.identifier, key) { Self.outlineNode(f.polygonCorners, color: .systemGray, radius: 0.006) }
            n.simdTransform = f.transform
        }
        var bx: [Box] = []
        for o in room.objects {
            seen.insert(o.identifier)
            let d = o.dimensions
            let name = String(describing: o.category)
            let key = String(format: "%@ %.2f %.2f %.2f", name, d.x, d.y, d.z)
            let n = reuse(o.identifier, key) { Self.objectNode(name: name, size: d) }
            n.simdTransform = o.transform
            let t = o.transform
            let c = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let ax = simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z) * (d.x / 2)
            let az = simd_float3(t.columns.2.x, t.columns.2.y, t.columns.2.z) * (d.z / 2)
            bx.append(Box(corners: [c - ax - az, c + ax - az, c + ax + az, c - ax + az].map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.z)) }))
        }
        for (id, e) in nodes where !seen.contains(id) { e.node.removeFromParentNode(); nodes[id] = nil }
        segments = segs
        boxes = bx
    }

    private func reuse(_ id: UUID, _ key: String, make: () -> SCNNode) -> SCNNode {
        if let e = nodes[id], e.key == key { return e.node }
        nodes[id]?.node.removeFromParentNode()
        let n = make()
        node.addChildNode(n)
        nodes[id] = (n, key)
        return n
    }

    // MARK: node builders (local frame of the RoomPlan element: x along, y up, z out)

    private static func material(_ c: Any) -> SCNMaterial {
        let m = SCNMaterial()
        m.diffuse.contents = c
        m.lightingModel = .constant
        m.isDoubleSided = true
        return m
    }

    /// Bars between consecutive corners (closed loop), so outlines stay visible at any distance.
    static func outlineNode(_ pts: [simd_float3], color: UIColor, radius: CGFloat) -> SCNNode {
        let root = SCNNode()
        let mat = material(color)
        for i in 0..<pts.count {
            let a = pts[i], b = pts[(i + 1) % pts.count]
            let len = simd_distance(a, b)
            guard len > 0.01 else { continue }
            let g = SCNCylinder(radius: radius, height: CGFloat(len))
            g.radialSegmentCount = 6
            g.materials = [mat]
            let n = SCNNode(geometry: g)
            n.simdPosition = (a + b) / 2
            // cylinder axis is +Y: rotate it onto a→b
            let dir = simd_normalize(b - a)
            n.simdOrientation = simd_quatf(from: simd_float3(0, 1, 0), to: dir)
            n.renderingOrder = 20
            root.addChildNode(n)
        }
        return root
    }

    static func panelNode(kind: String, width: Float, height: Float) -> SCNNode {
        let root = SCNNode()
        let color = colors[kind] ?? .white
        let w = max(0.01, width) / 2, h = max(0.01, height) / 2
        let edge: UIColor = kind == "wall" ? .white : color
        let outline = outlineNode([simd_float3(-w, -h, 0), simd_float3(w, -h, 0), simd_float3(w, h, 0), simd_float3(-w, h, 0)],
                                  color: edge, radius: kind == "wall" ? 0.008 : 0.012)
        outline.simdPosition.z = kind == "wall" ? 0 : 0.01
        root.addChildNode(outline)
        let fill = SCNPlane(width: CGFloat(w * 2), height: CGFloat(h * 2))
        let m = material(color.withAlphaComponent(kind == "wall" ? 0.10 : 0.30))
        m.writesToDepthBuffer = false
        fill.materials = [m]
        let fn = SCNNode(geometry: fill)
        fn.renderingOrder = 10
        root.addChildNode(fn)
        if kind == "wall", width > 0.4 {
            let l = label(String(format: "%.2f m", width), color: .white)
            l.simdPosition = simd_float3(0, 0, 0.03)
            root.addChildNode(l)
        } else if kind != "wall" {
            let l = label(kind.capitalized, color: color)
            l.simdPosition = simd_float3(0, h + 0.08, 0.03)
            root.addChildNode(l)
        }
        return root
    }

    static func objectNode(name: String, size d: simd_float3) -> SCNNode {
        let root = SCNNode()
        let x = d.x / 2, y = d.y / 2, z = d.z / 2
        let c = [simd_float3(-x, -y, -z), simd_float3(x, -y, -z), simd_float3(x, -y, z), simd_float3(-x, -y, z),
                 simd_float3(-x, y, -z), simd_float3(x, y, -z), simd_float3(x, y, z), simd_float3(-x, y, z)]
        root.addChildNode(outlineNode(Array(c[0..<4]), color: .systemYellow, radius: 0.005))
        root.addChildNode(outlineNode(Array(c[4..<8]), color: .systemYellow, radius: 0.005))
        for i in 0..<4 { root.addChildNode(outlineNode([c[i], c[i + 4]], color: .systemYellow, radius: 0.005)) }
        let l = label(String(format: "%@  %.1f×%.1f m", name.capitalized, d.x, d.z), color: .systemYellow)
        l.simdPosition = simd_float3(0, y + 0.1, 0)
        root.addChildNode(l)
        return root
    }

    /// Text on a camera-facing plane; images are cached per string.
    static func label(_ text: String, color: UIColor) -> SCNNode {
        let key = text + "|" + color.description
        let img: UIImage
        if let c = labelCache[key] { img = c } else {
            let font = UIFont.systemFont(ofSize: 44, weight: .bold)
            let size = (text as NSString).size(withAttributes: [.font: font])
            let r = UIGraphicsImageRenderer(size: CGSize(width: size.width + 36, height: size.height + 16))
            img = r.image { ctx in
                let rect = CGRect(origin: .zero, size: r.format.bounds.size)
                UIColor.black.withAlphaComponent(0.65).setFill()
                UIBezierPath(roundedRect: rect, cornerRadius: rect.height / 2).fill()
                (text as NSString).draw(at: CGPoint(x: 18, y: 8), withAttributes: [.font: font, .foregroundColor: color])
            }
            labelCache[key] = img
        }
        let h: CGFloat = 0.09
        let plane = SCNPlane(width: h * img.size.width / img.size.height, height: h)
        let m = material(img)
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        plane.materials = [m]
        let n = SCNNode(geometry: plane)
        n.renderingOrder = 30
        let b = SCNBillboardConstraint()
        b.freeAxes = .Y
        n.constraints = [b]
        return n
    }
}

/// Top-down view of the live room model, centred on the camera, north = the camera's facing.
struct MiniMap: View {
    @ObservedObject var overlay: RoomOverlay
    let camera: simd_float4x4?
    var body: some View {
        Canvas { ctx, size in
            guard let cam = camera else { return }
            let cx = CGFloat(cam.columns.3.x), cz = CGFloat(cam.columns.3.z)
            // heading: camera looks down -z; rotate the map so forward is up
            let f = simd_float3(-cam.columns.2.x, 0, -cam.columns.2.z)
            let yaw = atan2(CGFloat(f.x), CGFloat(-f.z))
            let scale = min(size.width, size.height) / 9.0          // 9 m across
            func pt(_ p: CGPoint) -> CGPoint {
                let dx = p.x - cx, dz = p.y - cz
                let rx = dx * cos(-yaw) - dz * sin(-yaw), rz = dx * sin(-yaw) + dz * cos(-yaw)
                return CGPoint(x: size.width / 2 + rx * scale, y: size.height / 2 + rz * scale)
            }
            for b in overlay.boxes {
                var p = Path()
                p.addLines(b.corners.map(pt))
                p.closeSubpath()
                ctx.stroke(p, with: .color(.white.opacity(0.8)), lineWidth: 1)
            }
            for s in overlay.segments {
                var p = Path()
                p.move(to: pt(s.a)); p.addLine(to: pt(s.b))
                ctx.stroke(p, with: .color(Color(RoomOverlay.colors[s.kind] ?? .white)), lineWidth: s.kind == "wall" ? 3 : 4)
            }
            var me = Path()
            me.move(to: CGPoint(x: size.width / 2, y: size.height / 2 - 8))
            me.addLine(to: CGPoint(x: size.width / 2 - 5, y: size.height / 2 + 5))
            me.addLine(to: CGPoint(x: size.width / 2 + 5, y: size.height / 2 + 5))
            me.closeSubpath()
            ctx.fill(me, with: .color(.yellow))
        }
        .frame(width: 130, height: 130)
        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.3)))
        .allowsHitTesting(false)
    }
}

/// What the colours on screen mean.
struct Legend: View {
    var kind: String = "ar"          // ar | object | fixture | material
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Legend").font(.caption.bold())
            row(dots: [.red, .yellow, .green], "Coverage dots: red = seen from few directions, green = well covered (aim for green everywhere)")
            row(.yellow, "Arrow: the nearest area that still needs coverage")
            row(Color(UIColor.systemBlue), "RoomPlan wall")
            row(Color(UIColor.systemOrange), "Door")
            row(Color(UIColor.systemCyan), "Window")
            row(Color(UIColor.systemPurple), "Opening")
            row(.white, "Furniture box (RoomPlan)")
            row(.yellow, "Small yellow pyramids: where photos were taken")
            Text("LiDAR mesh (grid button)").font(.caption.bold()).padding(.top, 2)
            row(dots: [Color(red: 0.2, green: 0.45, blue: 1), Color(red: 0.55, green: 0.35, blue: 0.2), Color(red: 0.9, green: 0.9, blue: 1)], "wall · floor · ceiling")
            row(dots: [Color(red: 1, green: 0.8, blue: 0.1), Color(red: 0.95, green: 0.3, blue: 0.65), Color(red: 0.2, green: 0.9, blue: 0.95), Color(red: 1, green: 0.55, blue: 0.1)], "table · seat · window · door")
            if kind == "object" { row(.yellow, "Fitted object box (your scan) and the tapped point") }
            if kind == "fixture" {
                row(Color(UIColor.systemTeal), "Fixture position")
                row(Color(UIColor.systemPink), "Measurement points")
            }
            if kind == "material" { row(.green, "Material sample square (tapped surface)") }
            row(dots: [.green, .yellow, .red], "Speed bar: green = good, yellow = careful, red = too fast (blur / tracking loss)")
            Text("Status chips").font(.caption.bold()).padding(.top, 2)
            row(.green, "OK (tracking, LiDAR, in room frame)")
            row(.yellow, "Aligning to the room scan")
            row(.orange, "Warning (low light, dropped frames, not aligned)")
            row(.red, "Problem (no depth, too fast, hot)")
            row(.teal, "RoomPlan progress")
            row(.purple, "Loop-closure prompt")
            row(.blue, "Info (exposure locked, saved)")
        }
        .padding(10)
        .frame(maxWidth: 300, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ c: Color, _ t: String) -> some View { row(dots: [c], t) }
    private func row(dots: [Color], _ t: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            HStack(spacing: 2) { ForEach(Array(dots.enumerated()), id: \.offset) { Circle().fill($0.element).frame(width: 9, height: 9) } }
                .frame(width: 32, alignment: .leading).padding(.top, 2)
            Text(t).font(.caption2)
        }
    }
}

/// Live LiDAR mesh coloured by ARKit classification (room overview without RoomPlan).
final class LiveMesh {
    let node = SCNNode()
    var enabled = false { didSet { node.isHidden = !enabled; if !enabled { node.childNodes.forEach { $0.removeFromParentNode() }; versions = [:] } } }
    private var versions: [UUID: Int] = [:]          // vertex count last built per anchor
    private var busy = false
    private var last = Date.distantPast
    private let q = DispatchQueue(label: "strata.livemesh", qos: .utility)

    /// Colours (RGBA) by ARMeshClassification raw value; also shown in the legend.
    static let palette: [UInt8: SIMD4<Float>] = [
        0: SIMD4(0.75, 0.75, 0.75, 0.35),   // none
        1: SIMD4(0.20, 0.45, 1.00, 0.35),   // wall
        2: SIMD4(0.55, 0.35, 0.20, 0.45),   // floor
        3: SIMD4(0.90, 0.90, 1.00, 0.30),   // ceiling
        4: SIMD4(1.00, 0.80, 0.10, 0.50),   // table
        5: SIMD4(0.95, 0.30, 0.65, 0.50),   // seat
        6: SIMD4(0.20, 0.90, 0.95, 0.45),   // window
        7: SIMD4(1.00, 0.55, 0.10, 0.50),   // door
    ]

    func update(_ frame: ARFrame?) {
        guard enabled, !busy, Date().timeIntervalSince(last) > 1.0, let frame else { return }
        last = Date()
        let anchors = frame.anchors.compactMap { $0 as? ARMeshAnchor }
        let todo = anchors.filter { versions[$0.identifier] != $0.geometry.vertices.count }
        guard !todo.isEmpty else { return }
        busy = true
        q.async {
            var built: [(UUID, SCNNode, Int)] = []
            for a in todo.prefix(24) {
                if let n = LiveMesh.node(for: a) { built.append((a.identifier, n, a.geometry.vertices.count)) }
            }
            DispatchQueue.main.async {
                for (id, n, count) in built {
                    self.node.childNode(withName: id.uuidString, recursively: false)?.removeFromParentNode()
                    n.name = id.uuidString
                    if self.enabled { self.node.addChildNode(n) }
                    self.versions[id] = count
                }
                self.busy = false
            }
        }
    }

    static func node(for a: ARMeshAnchor) -> SCNNode? {
        let g = a.geometry
        let vs = g.vertices, fs = g.faces
        guard vs.count > 0, fs.count > 0 else { return nil }
        var verts = [SCNVector3](repeating: SCNVector3(0, 0, 0), count: vs.count)
        let vp = vs.buffer.contents() + vs.offset
        for k in 0..<vs.count {
            let p = vp.advanced(by: k * vs.stride).assumingMemoryBound(to: Float.self)
            verts[k] = SCNVector3(p[0], p[1], p[2])
        }
        var idx = [UInt32](repeating: 0, count: fs.count * 3)
        let fp = fs.buffer.contents()
        for k in 0..<(fs.count * 3) {
            idx[k] = fs.bytesPerIndex == 4 ? fp.load(fromByteOffset: k * 4, as: UInt32.self) : UInt32(fp.load(fromByteOffset: k * 2, as: UInt16.self))
        }
        var cols = [SIMD4<Float>](repeating: palette[0]!, count: vs.count)
        if let cl = g.classification {
            let cp = cl.buffer.contents() + cl.offset
            for f in 0..<fs.count {
                let c = palette[cp.load(fromByteOffset: f * cl.stride, as: UInt8.self)] ?? palette[0]!
                for j in 0..<3 { cols[Int(idx[3 * f + j])] = c }
            }
        }
        let cs = SCNGeometrySource(data: cols.withUnsafeBufferPointer { Data(buffer: $0) }, semantic: .color, vectorCount: cols.count,
                                   usesFloatComponents: true, componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
        let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .triangles,
                                    primitiveCount: fs.count, bytesPerIndex: 4)
        let geo = SCNGeometry(sources: [SCNGeometrySource(vertices: verts), cs], elements: [el])
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.isDoubleSided = true
        m.transparencyMode = .singleLayer
        m.writesToDepthBuffer = false
        geo.materials = [m]
        let n = SCNNode(geometry: geo)
        n.simdTransform = a.transform
        n.renderingOrder = 5
        return n
    }
}

/// Small camera frustums where stills were taken, so coverage is visible while shooting.
final class StillMarkers {
    let node = SCNNode()
    private let haptic = UIImpactFeedbackGenerator(style: .soft)
    private lazy var geometry: SCNGeometry = {
        // pyramid: apex at the camera, base 6 cm ahead (−Z), 4:3
        let a = SCNVector3(0, 0, 0)
        let w: Float = 0.025, h: Float = 0.019, z: Float = -0.06
        let c = [SCNVector3(-w, h, z), SCNVector3(w, h, z), SCNVector3(w, -h, z), SCNVector3(-w, -h, z)]
        let src = SCNGeometrySource(vertices: [a] + c)
        let idx: [UInt16] = [0, 1, 0, 2, 0, 3, 0, 4, 1, 2, 2, 3, 3, 4, 4, 1]
        let g = SCNGeometry(sources: [src], elements: [SCNGeometryElement(indices: idx, primitiveType: .line)])
        let m = SCNMaterial(); m.diffuse.contents = UIColor.systemYellow; m.lightingModel = .constant
        g.materials = [m]
        return g
    }()

    func add(_ t: simd_float4x4) {
        let n = SCNNode(geometry: geometry)
        n.simdTransform = t
        node.addChildNode(n)
        if node.childNodes.count > 400 { node.childNodes.first?.removeFromParentNode() }
        haptic.impactOccurred(intensity: 0.5)
    }

    func clear() { node.childNodes.forEach { $0.removeFromParentNode() } }
}

/// Top-right controls shared by the AR screens: legend button, RoomPlan overlay toggle, minimap.
/// Also keeps the overlay node attached to the AR scene and fed from the recorder.
struct ARSideHUD: View {
    @ObservedObject var rec: ARRecorder
    @ObservedObject var overlay: RoomOverlay
    var legendKind = "ar"
    @State private var showLegend = false
    @State private var markers = StillMarkers()
    @State private var liveMesh = LiveMesh()
    @State private var meshOn = false
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            HStack(spacing: 8) {
                if rec.hud.room != nil {
                    Button { overlay.visible.toggle() } label: {
                        Image(systemName: overlay.visible ? "eye" : "eye.slash")
                            .font(.title3).padding(8).background(.ultraThinMaterial, in: Circle())
                    }
                }
                Button { meshOn.toggle(); liveMesh.enabled = meshOn } label: {
                    Image(systemName: meshOn ? "square.grid.3x3.fill" : "square.grid.3x3")
                        .font(.title3).padding(8).background(.ultraThinMaterial, in: Circle())
                }
                Button { showLegend.toggle() } label: {
                    Image(systemName: showLegend ? "xmark" : "questionmark")
                        .font(.title3.bold()).frame(width: 22, height: 22).padding(8).background(.ultraThinMaterial, in: Circle())
                }
            }
            if showLegend { Legend(kind: legendKind) }
            if rec.hud.room != nil && overlay.visible && !showLegend {
                TimelineView(.periodic(from: .now, by: 0.25)) { _ in
                    MiniMap(overlay: overlay, camera: rec.session?.currentFrame?.camera.transform)
                }
            }
        }
        .onAppear {
            rec.onRoomUpdate = { [weak overlay] room in overlay?.update(room) }
            let m = markers
            rec.onStill = { t in m.add(t) }
        }
        .onReceive(tick) { _ in
            if overlay.node.parent == nil, let root = rec.view?.scene.rootNode { root.addChildNode(overlay.node) }
            if markers.node.parent == nil, let root = rec.view?.scene.rootNode { root.addChildNode(markers.node) }
            if liveMesh.node.parent == nil, let root = rec.view?.scene.rootNode { root.addChildNode(liveMesh.node) }
            liveMesh.update(rec.session?.currentFrame)
        }
        .onChange(of: rec.state) { _, s in if s == .recording { overlay.clear(); markers.clear() } }
    }
}
