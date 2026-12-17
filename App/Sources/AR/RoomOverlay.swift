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

    func clear() {
        node.childNodes.forEach { $0.removeFromParentNode() }
        segments = []; boxes = []
    }

    func update(_ room: CapturedRoom) {
        node.childNodes.forEach { $0.removeFromParentNode() }
        var segs: [Seg] = []
        func panel(_ t: simd_float4x4, _ d: simd_float3, _ kind: String, inset: Float) {
            let g = SCNBox(width: CGFloat(max(0.01, d.x)), height: CGFloat(max(0.01, d.y)), length: CGFloat(0.005 + inset), chamferRadius: 0)
            let m = SCNMaterial()
            m.diffuse.contents = (Self.colors[kind] ?? .white).withAlphaComponent(kind == "wall" ? 0.18 : 0.45)
            m.lightingModel = .constant
            m.isDoubleSided = true
            m.writesToDepthBuffer = false
            g.materials = [m]
            let n = SCNNode(geometry: g)
            n.simdTransform = t
            n.renderingOrder = 10
            node.addChildNode(n)
            // top-down segment along the element's local x
            let c = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let x = simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z) * (d.x / 2)
            segs.append(Seg(a: CGPoint(x: CGFloat(c.x - x.x), y: CGFloat(c.z - x.z)),
                            b: CGPoint(x: CGFloat(c.x + x.x), y: CGFloat(c.z + x.z)), kind: kind))
        }
        room.walls.forEach { panel($0.transform, $0.dimensions, "wall", inset: 0) }
        room.doors.forEach { panel($0.transform, $0.dimensions, "door", inset: 0.01) }
        room.windows.forEach { panel($0.transform, $0.dimensions, "window", inset: 0.01) }
        room.openings.forEach { panel($0.transform, $0.dimensions, "opening", inset: 0.01) }
        var bx: [Box] = []
        for o in room.objects {
            let d = o.dimensions
            let g = SCNBox(width: CGFloat(d.x), height: CGFloat(d.y), length: CGFloat(d.z), chamferRadius: 0)
            let m = SCNMaterial()
            m.diffuse.contents = UIColor.white
            m.fillMode = .lines
            m.lightingModel = .constant
            g.materials = [m]
            let n = SCNNode(geometry: g)
            n.simdTransform = o.transform
            node.addChildNode(n)
            let t = o.transform
            let c = simd_float3(t.columns.3.x, t.columns.3.y, t.columns.3.z)
            let ax = simd_float3(t.columns.0.x, t.columns.0.y, t.columns.0.z) * (d.x / 2)
            let az = simd_float3(t.columns.2.x, t.columns.2.y, t.columns.2.z) * (d.z / 2)
            bx.append(Box(corners: [c - ax - az, c + ax - az, c + ax + az, c - ax + az].map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.z)) }))
        }
        segments = segs
        boxes = bx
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

/// Top-right controls shared by the AR screens: legend button, RoomPlan overlay toggle, minimap.
/// Also keeps the overlay node attached to the AR scene and fed from the recorder.
struct ARSideHUD: View {
    @ObservedObject var rec: ARRecorder
    @ObservedObject var overlay: RoomOverlay
    var legendKind = "ar"
    @State private var showLegend = false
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
        }
        .onReceive(tick) { _ in
            if overlay.node.parent == nil, let root = rec.view?.scene.rootNode { root.addChildNode(overlay.node) }
        }
        .onChange(of: rec.state) { _, s in if s == .recording { overlay.clear() } }
    }
}
