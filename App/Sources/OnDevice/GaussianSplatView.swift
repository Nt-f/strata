import MetalKit
import MetalSplatter
import simd
import SplatIO
import SwiftUI
import UniformTypeIdentifiers

/// Real Gaussian-splat rendering (MetalSplatter: depth-sorted, alpha-blended anisotropic splats) of a
/// .ply / .splat / .spz file: the phone's splat preview, or a splat trained on the PC (AirDrop / Files).
struct GaussianSplatScreen: View {
    let url: URL
    let title: String
    /// PC-trained splats (COLMAP frame) are +Y down; the phone's own preview is ARKit +Y up.
    @State private var upsideDown: Bool
    @State private var status = "Loading splats…"
    @State private var failed = false
    @State private var orbit = SplatOrbit()
    @State private var reloadKey = 0

    init(url: URL, title: String = "Gaussian splats", upsideDown: Bool = false) {
        self.url = url
        self.title = title
        _upsideDown = State(initialValue: upsideDown)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            SplatMetalView(url: url, upsideDown: upsideDown, orbit: orbit) { s, bad in status = s; failed = bad }
                .id(reloadKey)
                .ignoresSafeArea()
                .gesture(orbit.gestures)
                .simultaneousGesture(TapGesture(count: 2).onEnded { orbit.reset() })
            VStack(spacing: 6) {
                Text(status).font(.caption).foregroundStyle(failed ? .red : .secondary)
                HStack(spacing: 14) {
                    Toggle("Upside down", isOn: $upsideDown).toggleStyle(.button)
                    Button("Reset view") { orbit.reset() }
                }
                .font(.callout)
                Text("Drag to turn · pinch to zoom · two fingers to pan · double-tap to reset")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
            .padding()
        }
        .onChange(of: upsideDown) { _, _ in reloadKey += 1 }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Orbit camera state shared by the gestures and the renderer (read every frame, not observed).
final class SplatOrbit {
    var target = SIMD3<Float>(0, 0, 0)
    var yaw: Float = 0
    var pitch: Float = -0.35
    var distance: Float = 2
    var home: (SIMD3<Float>, Float) = (SIMD3<Float>(0, 0, 0), 2)
    private var start: (yaw: Float, pitch: Float, distance: Float, target: SIMD3<Float>)?

    func frame(center: SIMD3<Float>, radius: Float) {
        target = center
        distance = max(0.3, radius * 2.2)
        home = (center, distance)
        yaw = 0
        pitch = -0.35
    }

    func reset() {
        target = home.0
        distance = home.1
        yaw = 0
        pitch = -0.35
    }

    var eye: SIMD3<Float> {
        let d = SIMD3<Float>(cos(pitch) * sin(yaw), -sin(pitch), cos(pitch) * cos(yaw))
        return target + d * distance
    }

    var view: simd_float4x4 { SplatMath.lookAt(eye: eye, center: target, up: SIMD3<Float>(0, 1, 0)) }

    private func begin() {
        if start == nil { start = (yaw, pitch, distance, target) }
    }

    /// Set while the two-finger pan (UIKit recogniser on the Metal view) is active: no turning then.
    var panning = false

    /// One finger drag: turn. Pinch: zoom. (Two-finger pan: SplatMetalRenderer.twoFingerPan.)
    var gestures: some Gesture {
        let drag = DragGesture(minimumDistance: 1)
            .onChanged { [self] g in
                begin()
                guard let s = start, !panning else { return }
                yaw = s.yaw - Float(g.translation.width) * 0.008
                pitch = max(-1.45, min(1.45, s.pitch - Float(g.translation.height) * 0.008))
            }
            .onEnded { [self] _ in start = nil }
        let pinch = MagnifyGesture()
            .onChanged { [self] g in
                begin()
                guard let s = start else { return }
                distance = max(0.05, s.distance / Float(max(0.1, g.magnification)))
            }
            .onEnded { [self] _ in start = nil }
        return SimultaneousGesture(pinch, drag)
    }

    /// Moves the target in the screen plane (used by the two-finger pan recogniser).
    func pan(dx: Float, dy: Float) {
        let v = view
        let right = SIMD3<Float>(v.columns.0.x, v.columns.1.x, v.columns.2.x)
        let up = SIMD3<Float>(v.columns.0.y, v.columns.1.y, v.columns.2.y)
        let k = distance * 0.0015
        target += (-right * dx + up * dy) * k
    }
}

enum SplatMath {
    static func lookAt(eye: SIMD3<Float>, center: SIMD3<Float>, up: SIMD3<Float>) -> simd_float4x4 {
        let f = simd_normalize(center - eye)
        let s = simd_normalize(simd_cross(f, up))
        let u = simd_cross(s, f)
        return simd_float4x4(columns: (SIMD4<Float>(s.x, u.x, -f.x, 0),
                                       SIMD4<Float>(s.y, u.y, -f.y, 0),
                                       SIMD4<Float>(s.z, u.z, -f.z, 0),
                                       SIMD4<Float>(-simd_dot(s, eye), -simd_dot(u, eye), simd_dot(f, eye), 1)))
    }

    static func perspective(fovy: Float, aspect: Float, near: Float, far: Float) -> simd_float4x4 {
        let ys = 1 / tanf(fovy * 0.5)
        let xs = ys / aspect
        let zs = far / (near - far)
        return simd_float4x4(columns: (SIMD4<Float>(xs, 0, 0, 0),
                                       SIMD4<Float>(0, ys, 0, 0),
                                       SIMD4<Float>(0, 0, zs, -1),
                                       SIMD4<Float>(0, 0, zs * near, 0)))
    }

    /// 180° about X: COLMAP (+Y down, +Z forward) <-> ARKit (+Y up, +Z back).
    static let flipX = simd_float4x4(columns: (SIMD4<Float>(1, 0, 0, 0), SIMD4<Float>(0, -1, 0, 0),
                                               SIMD4<Float>(0, 0, -1, 0), SIMD4<Float>(0, 0, 0, 1)))
}

struct SplatMetalView: UIViewRepresentable {
    let url: URL
    let upsideDown: Bool
    let orbit: SplatOrbit
    let onStatus: (String, Bool) -> Void

    func makeCoordinator() -> SplatMetalRenderer { SplatMetalRenderer(orbit: orbit) }

    func makeUIView(context: Context) -> MTKView {
        let v = MTKView(frame: .zero, device: MTLCreateSystemDefaultDevice())
        v.colorPixelFormat = .bgra8Unorm_srgb
        v.depthStencilPixelFormat = .depth32Float
        v.sampleCount = 1
        v.clearColor = MTLClearColor(red: 0.04, green: 0.04, blue: 0.05, alpha: 1)
        v.preferredFramesPerSecond = 60
        v.backgroundColor = .black
        let r = context.coordinator
        v.delegate = r
        let pan = UIPanGestureRecognizer(target: r, action: #selector(SplatMetalRenderer.twoFingerPan(_:)))
        pan.minimumNumberOfTouches = 2
        pan.maximumNumberOfTouches = 2
        pan.cancelsTouchesInView = false
        v.addGestureRecognizer(pan)
        let report = onStatus
        let flip = upsideDown
        let u = url
        Task { @MainActor in
            do {
                let n = try await r.load(u, view: v, upsideDown: flip)
                report("\(NumberFormatter.localizedString(from: NSNumber(value: n), number: .decimal)) splats", false)
            } catch {
                Diagnostics.log("splat viewer: \(u.lastPathComponent): \(error.localizedDescription)")
                report("Couldn't open the splats: \(error.localizedDescription)", true)
            }
        }
        return v
    }

    func updateUIView(_ v: MTKView, context: Context) {}
}

@MainActor
final class SplatMetalRenderer: NSObject, MTKViewDelegate {
    let orbit: SplatOrbit
    private var renderer: SplatRenderer?
    private var queue: MTLCommandQueue?
    private var model = matrix_identity_float4x4
    private var drawableSize = CGSize(width: 1, height: 1)
    private var far: Float = 100
    private let inFlight = DispatchSemaphore(value: 3)
    private var lastPan = CGPoint.zero

    init(orbit: SplatOrbit) { self.orbit = orbit }

    func load(_ url: URL, view: MTKView, upsideDown: Bool) async throws -> Int {
        guard let device = view.device, let q = device.makeCommandQueue() else { throw SplatLoadError.noMetal }
        queue = q
        let colour = view.colorPixelFormat, depth = view.depthStencilPixelFormat
        // reading and encoding a million splats takes a few seconds: off the main thread
        let (chunk, centre, radius) = try await Task.detached(priority: .userInitiated) { () async throws -> (SplatChunk, SIMD3<Float>, Float) in
            let reader = try AutodetectSceneReader(url)
            let points = try await reader.readAll()
            guard !points.isEmpty else { throw SplatLoadError.empty }
            // robust centre/size: median and 85th-percentile distance of a sample
            let step = max(1, points.count / 20000)
            var xs: [Float] = [], ys: [Float] = [], zs: [Float] = []
            for i in stride(from: 0, to: points.count, by: step) {
                let p = points[i].position
                xs.append(p.x); ys.append(p.y); zs.append(p.z)
            }
            func median(_ a: [Float]) -> Float { let s = a.sorted(); return s[s.count / 2] }
            let c = SIMD3<Float>(median(xs), median(ys), median(zs))
            var ds: [Float] = []
            for i in 0..<xs.count { ds.append(simd_length(SIMD3<Float>(xs[i], ys[i], zs[i]) - c)) }
            ds.sort()
            let r = max(0.2, ds[min(ds.count - 1, Int(Double(ds.count) * 0.85))])
            let chunk = try SplatChunk(device: device, from: points)
            return (chunk, c, r)
        }.value
        let splat = try SplatRenderer(device: device, colorFormat: colour, depthFormat: depth, sampleCount: 1,
                                      maxViewCount: 1, maxSimultaneousRenders: 3)
        await splat.addChunk(chunk)
        model = upsideDown ? SplatMath.flipX : matrix_identity_float4x4
        let c4 = model * SIMD4<Float>(centre, 1)
        orbit.frame(center: SIMD3<Float>(c4.x, c4.y, c4.z), radius: radius)
        far = max(50, radius * 40)
        renderer = splat
        return chunk.splatCount
    }

    @objc func twoFingerPan(_ g: UIPanGestureRecognizer) {
        let t = g.translation(in: g.view)
        switch g.state {
        case .began: lastPan = .zero; orbit.panning = true
        case .ended, .cancelled, .failed: orbit.panning = false; return
        default: break
        }
        orbit.pan(dx: Float(t.x - lastPan.x), dy: Float(t.y - lastPan.y))
        lastPan = t
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) { drawableSize = size }

    func draw(in view: MTKView) {
        guard let renderer, renderer.isReadyToRender, let queue, let drawable = view.currentDrawable else { return }
        _ = inFlight.wait(timeout: .distantFuture)
        guard let cb = queue.makeCommandBuffer() else { inFlight.signal(); return }
        let sem = inFlight
        cb.addCompletedHandler { _ in sem.signal() }
        let w = max(1, drawableSize.width), h = max(1, drawableSize.height)
        let proj = SplatMath.perspective(fovy: 60 * .pi / 180, aspect: Float(w / h), near: 0.02, far: far)
        let vp = SplatRenderer.ViewportDescriptor(viewport: MTLViewport(originX: 0, originY: 0, width: Double(w), height: Double(h), znear: 0, zfar: 1),
                                                  projectionMatrix: proj, viewMatrix: orbit.view * model,
                                                  screenSize: SIMD2<Int>(Int(w), Int(h)))
        var drew = false
        do {
            drew = try renderer.render(viewports: [vp], colorTexture: drawable.texture, colorStoreAction: .store,
                                       depthTexture: view.depthStencilTexture, rasterizationRateMap: nil,
                                       renderTargetArrayLength: 0, to: cb)
        } catch {
            drew = false
        }
        if drew { cb.present(drawable) }
        cb.commit()
    }
}

enum SplatLoadError: LocalizedError {
    case noMetal, empty
    var errorDescription: String? {
        switch self {
        case .noMetal: return "Metal isn't available"
        case .empty: return "the file has no splats"
        }
    }
}

/// Library row: open a splat file from Files / AirDrop (e.g. the PC's trained room) in the viewer.
struct OpenSplatFileButton: View {
    struct Opened: Identifiable { let id = UUID(); let url: URL }
    @State private var picking = false
    @State private var opened: Opened?
    var body: some View {
        Button { picking = true } label: { Label("Open a splat file (.ply, .splat, .spz)", systemImage: "sparkles") }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.item]) { result in
                guard case .success(let src) = result else { return }
                let ok = src.startAccessingSecurityScopedResource()
                defer { if ok { src.stopAccessingSecurityScopedResource() } }
                let dst = FileManager.default.temporaryDirectory.appendingPathComponent("opened_" + src.lastPathComponent)
                try? FileManager.default.removeItem(at: dst)
                do {
                    try FileManager.default.copyItem(at: src, to: dst)
                    opened = Opened(url: dst)
                } catch {
                    Diagnostics.log("open splat: \(error.localizedDescription)")
                }
            }
            .fullScreenCover(item: $opened) { o in
                NavigationStack {
                    GaussianSplatScreen(url: o.url, title: o.url.deletingPathExtension().lastPathComponent
                                            .replacingOccurrences(of: "opened_", with: ""),
                                        upsideDown: true)
                        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Done") { opened = nil } } }
                }
            }
    }
}
