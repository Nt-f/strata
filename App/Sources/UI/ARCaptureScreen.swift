import ARKit
import SceneKit
import StrataCore
import SwiftUI

// One AR screen for every tracked capture (room, object, fixture, material, placement photos, quick
// scan). Layout, top to bottom: close + title · one problem line (only when something is wrong) ·
// camera · one instruction card with one big button that says what it does.

/// Owns the recorder and the per-kind tools for one open capture screen.
final class ARCaptureModel: ObservableObject {
    let project: ProjectItem?
    let kind: AssetKind?
    let rec = ARRecorder()
    let object = ObjectTool()
    let fixture = FixtureTool()
    let material = MaterialTool()
    let overlay = RoomOverlay()
    let markers = StillMarkers()
    let liveMesh = LiveMesh()
    let namer: TakeNamer
    let settings = CaptureSettings.load()

    @Published var saved: SavedTake?
    @Published var meshOn = false
    /// Overhead map of the LiDAR points (and the live room model) in a corner.
    @Published var mapOn = false
    @Published var mapExpanded = false
    /// Spots the scan missed (enclosed holes in the overhead coverage), refreshed every few seconds.
    @Published var gaps: [CoverageGaps.Gap] = []
    private var gapsBusy = false
    private var gapsAt = Date.distantPast
    /// What the user typed as the name (objects, materials). Empty = automatic ("Object 3").
    @Published var typedName = ""
    let anchorName: String?
    /// Set when this screen drives a DJI Osmo 360 (kind is then `.photos`).
    let osmo: OsmoSession?

    var profile: ARProfile {
        switch kind {
        case .room: return .room
        case .object: return .object
        case .fixture: return .fixture
        case .photos: return .photos
        case .material: return .material
        default: return .standard
        }
    }

    /// Takes that get a quality grade (continuous scans you walk around for).
    var gradesQuality: Bool { kind == nil || kind == .room || kind == .object }
    /// Modes that show the coverage dots and the "not covered yet" arrow.
    var showsCoverage: Bool { settings.coverageOverlay && (kind == nil || kind == .room) }

    init(project: ProjectItem?, kind: AssetKind?, osmo: Bool = false) {
        self.project = project
        self.kind = kind
        self.osmo = osmo ? OsmoSession(rec: rec) : nil
        namer = TakeNamer(project: project, kind: kind)
        var anchorMap: ARWorldMap?
        if let project, let kind, kind.isPosed, let a = ProjectStore.shared.anchorMap(for: project) {
            anchorMap = a.map
            anchorName = project.manifest?.assets.first { $0.id == a.id }?.name ?? "the room scan"
        } else {
            anchorName = nil
        }
        // order matters: profile, then settings (profile overrides apply), then the anchor map,
        // all before the AR view starts the session
        rec.profile = profile
        rec.settings = settings
        rec.anchorMap = anchorMap
        if osmo { namer.setStem("Osmo") }
        if kind == .fixture { namer.setStem(fixture.category.capitalized) }
        if kind == .object {
            // show the LiDAR mesh so you can see what's been covered around the object
            meshOn = true
            liveMesh.enabled = true
        }

        let (object, fixture, material) = (self.object, self.fixture, self.material)
        rec.onWillFinish = { [weak rec] folder, frame in
            switch kind {
            case .object:
                object.finish(folder: folder, anchors: frame?.anchors.compactMap { $0 as? ARMeshAnchor } ?? [])
            case .fixture:
                let files = (try? FileManager.default.contentsOfDirectory(atPath: folder.appendingPathComponent("stills").path)) ?? []
                fixture.finish(folder: folder, stills: files.filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".heic") }.count)
            case .material:
                material.finish(folder: folder, torch: rec?.torchReport ?? [:])
            default: break
            }
        }
        rec.onStarted = { [weak self] folder in self?.osmo?.begin(folder: folder) }
        rec.onFinished = { [weak self] folder in self?.finished(folder) }
        rec.onRoomUpdate = { [weak overlay] room in overlay?.update(room) }
        let m = markers
        rec.onStill = { t in m.add(t) }
    }

    /// Called by the AR view once it exists: hook up the scene and start the camera.
    func attach(_ v: ARSCNView) {
        rec.view = v
        for n in [object.node, fixture.node, material.node, overlay.node, markers.node, liveMesh.node, liveMesh.occluders] where n.parent == nil {
            v.scene.rootNode.addChildNode(n)
        }
        rec.startPreview()
    }

    func appear() { namer.install(); osmo?.remote.open() }
    func disappear() {
        osmo?.end()
        osmo?.remote.close()
        namer.uninstall()
    }

    /// Twice a second: live box fit, material angle guide, classified mesh.
    func tick() {
        switch kind {
        case .material:
            if let t = rec.session?.currentFrame?.camera.transform { material.update(camera: t, recording: rec.state == .recording,
                                                                                      steady: rec.hud.angSpeed < 0.3 && rec.hud.linSpeed < 0.12) }
        default: break
        }
        liveMesh.update(rec.session?.currentFrame)
        refreshGaps()
    }

    /// Recomputes coverage gaps in the background while the map is up or a room is being scanned.
    func refreshGaps(force: Bool = false) {
        guard force || ((mapOn || kind == .room) && rec.state == .recording) else { return }
        guard !gapsBusy, force || Date().timeIntervalSince(gapsAt) > 3 else { return }
        let xz = gapInput
        guard xz.count > 20 else { return }
        gapsBusy = true
        gapsAt = Date()
        DispatchQueue.global(qos: .utility).async {
            let g = CoverageGaps.find(xz: xz, cell: Double(LiveMesh.cell), minPerCell: 1)
            DispatchQueue.main.async { self.gaps = g; self.gapsBusy = false }
        }
    }

    /// Occupied 25 cm columns of the whole LiDAR mesh (cell centres; duplicates across anchors are fine).
    private var gapInput: [(Double, Double)] {
        liveMesh.cells.values.flatMap { $0.map { (Double($0.x), Double($0.y)) } }
    }

    /// One line for the saved card after a room scan.
    static func gapNote(_ g: [CoverageGaps.Gap]) -> String? {
        guard !g.isEmpty else { return nil }
        let area = g.reduce(0) { $0 + $1.area }
        return String(format: "Gap check: %ld spot%@ not scanned (%.1f m²), red on the map. Scan them in another take if they matter.",
                      g.count, g.count == 1 ? "" : "s", area)
    }

    /// Points for the overhead map (flattened, at most ~12k).
    var mapPoints: [SIMD3<Float>] {
        let all = liveMesh.points.values
        let n = all.reduce(0) { $0 + $1.count }
        let stride = max(1, n / 12000)
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(n / stride + 1)
        var i = 0
        for ps in all { for p in ps { if i % stride == 0 { out.append(p) }; i += 1 } }
        return out
    }

    func toggleMesh() {
        meshOn.toggle()
        liveMesh.enabled = meshOn
    }

    private var screenCentre: CGPoint? {
        guard let v = rec.view else { return nil }
        return CGPoint(x: v.bounds.midX, y: v.bounds.midY)
    }

    func tapped(_ p: CGPoint) {
        guard rec.state == .idle || kind == .fixture else { return }
        switch kind {
        case .material: if rec.state == .idle { saved = nil; material.tap(rec.view, at: p) }
        case .fixture: if rec.state == .recording { fixture.measureTap(rec.view, at: p) }
        default: break
        }
    }

    // MARK: actions

    func selectMaterialAtCentre() {
        saved = nil
        guard let c = screenCentre else { return }
        material.tap(rec.view, at: c)
        if material.origin == nil { rec.hud_message("No surface under the +. Move closer and aim at a flat area.") }
    }

    func setFixtureCategory(_ c: String) {
        fixture.category = c
        namer.setStem(c.capitalized)
    }

    func placeFixture() {
        guard rec.state == .idle, rec.canStart, let c = screenCentre else { return }
        guard fixture.place(rec.view, at: c) else {
            rec.hud_message("No surface under the +. Move closer and aim at the fixture.")
            return
        }
        start()
    }

    /// Detailed object (Apple Object Capture): makes the asset folder (capture.json + object.json) and
    /// releases the AR camera so Apple's session can take it. Returns (folder, name) to open it with.
    func prepareDetailed() -> (folder: URL, name: String)? {
        guard rec.state == .idle else { return nil }
        let t = typedName.trimmingCharacters(in: .whitespaces)
        if !t.isEmpty { namer.setName(t) }
        let name = namer.name
        guard let folder = try? CaptureStore.shared.newCapture(name: name) else {
            Diagnostics.log("detailed scan: couldn't create the asset folder")
            return nil
        }
        // Where it sits in the room, for the PC to place the detailed model: the point under the
        // crosshair and the LiDAR mesh seen so far (both in the project frame when relocalized).
        let aligned = rec.reloc == .aligned
        CaptureStore.shared.updateAsset(folder) { $0.relocalized = aligned }
        var seed: Any = NSNull()
        if let c = screenCentre, let h = SceneTap.hit(rec.view, at: c) { seed = SceneTap.vec(h.point) }
        let anchors: [ARMeshAnchor] = (rec.session?.currentFrame?.anchors ?? []).compactMap { $0 as? ARMeshAnchor }
        var meta: [String: Any] = ["name": name, "started": Naming.iso(Date()), "finished": true,
                                   "profile": "object", "capture": "object-capture"]
        CaptureStore.shared.decorate(&meta, folder: folder)
        SceneTap.writeJSON(meta, to: folder.appendingPathComponent("capture.json"))
        let placed = !(seed is NSNull) && !anchors.isEmpty
        SceneTap.writeJSON(["category": t.isEmpty ? "object" : t.lowercased(), "box": NSNull(), "seed": seed,
                            "fit_source": "none", "extract": "object-capture", "fitted_at": Naming.iso(Date()),
                            "note": placed ? "Object Capture model in object/model_oc.usdz (its own frame); the PC places it using mesh/mesh.ply around seed"
                                           : "Object Capture only: model in object/model_oc.usdz, its own frame (not placed in the room)"],
                           to: folder.appendingPathComponent("object.json"))
        if !anchors.isEmpty {
            let dir = folder.appendingPathComponent("mesh", isDirectory: true)
            DispatchQueue.global(qos: .utility).async {
                do {
                    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    let r = try MeshExporter.export(anchors: anchors, to: dir.appendingPathComponent("mesh.ply"))
                    Diagnostics.log("detailed scan: saved the room mesh around it (\(r.faces) triangles)")
                } catch {
                    Diagnostics.log("detailed scan: couldn't save the room mesh: \(error.localizedDescription)")
                }
            }
        }
        rec.pause()
        return (folder, name)
    }

    /// Lets go of the AR camera (before Object Capture takes over).
    func releaseCamera() { rec.pause() }

    func start() {
        guard rec.state == .idle, rec.canStart else { return }
        saved = nil
        rec.settings = settings
        switch kind {
        case .object:
            // a plain LiDAR scan; the object is extracted later. Remember where it was aimed as a hint.
            let t = typedName.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { namer.setName(t) }
            object.setCategory(t.isEmpty ? "object" : t.lowercased())
            if let c = screenCentre { object.markSeed(rec.view, at: c) }
        case .material:
            let t = typedName.trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { namer.setName(t) }
            material.label = namer.name
            rec.materialTorch = material.useTorch
        default: break
        }
        overlay.clear()
        markers.clear()
        rec.start(name: namer.name)
    }

    func save() {
        guard rec.state == .recording else { return }
        if kind == .material { material.freeze() }
        if kind == .fixture { fixture.freeze() }
        osmo?.end()
        rec.stop()
    }

    private func finished(_ folder: URL) {
        let name = kind == nil ? "to Library" : (CaptureStore.shared.asset(for: folder)?.name ?? namer.name)
        var take = SavedTake(folder: folder, name: name, warning: rec.hud.message)
        if kind == .room {
            let xz = gapInput
            let g = xz.count > 20 ? CoverageGaps.find(xz: xz, cell: Double(LiveMesh.cell), minPerCell: 1) : []
            gaps = g
            if xz.count <= 20 { Diagnostics.log("room scan gap check skipped: no LiDAR mesh in this session (\(xz.count) cells)") }
            if let note = Self.gapNote(g) {
                take.warning = [take.warning, note].compactMap { $0 }.joined(separator: "\n")
                Diagnostics.log("room scan gap check: \(g.count) gaps, \(g.map { String(format: "%.2f", $0.area) })")
            }
        }
        rec.clearMessage()
        take.checkingQuality = gradesQuality
        saved = take
        switch kind {
        case .object: object.reset(); typedName = ""
        case .fixture: fixture.reset()
        case .material: material.reset(); typedName = ""
        default: break
        }
        namer.advance()
        guard gradesQuality else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let r = QualityStore.report(for: folder)
            DispatchQueue.main.async {
                guard self.saved?.folder == folder else { return }
                self.saved?.report = r
                self.saved?.checkingQuality = false
            }
        }
    }

    func another() { saved = nil }

    func retake() {
        guard let s = saved else { return }
        namer.discard(s.folder)
        saved = nil
    }
}

struct ARCaptureScreen: View {
    @StateObject private var m: ARCaptureModel
    let onClose: () -> Void
    let onDetailedScan: (URL, String) -> Void

    init(project: ProjectItem?, kind: AssetKind?, osmo: Bool = false, onClose: @escaping () -> Void, onDetailedScan: @escaping (URL, String) -> Void) {
        _m = StateObject(wrappedValue: ARCaptureModel(project: project, kind: kind, osmo: osmo))
        self.onClose = onClose
        self.onDetailedScan = onDetailedScan
    }

    var body: some View {
        ARCaptureContent(m: m, rec: m.rec, object: m.object, fixture: m.fixture, material: m.material, namer: m.namer,
                         overlay: m.overlay, onClose: onClose, onDetailedScan: onDetailedScan)
            .onAppear { m.appear() }
            .onDisappear { m.disappear() }
    }
}

struct ARCaptureContent: View {
    @ObservedObject var m: ARCaptureModel
    @ObservedObject var rec: ARRecorder
    @ObservedObject var object: ObjectTool
    @ObservedObject var fixture: FixtureTool
    @ObservedObject var material: MaterialTool
    @ObservedObject var namer: TakeNamer
    @ObservedObject var overlay: RoomOverlay
    let onClose: () -> Void
    let onDetailedScan: (URL, String) -> Void

    @State private var help = false
    @State private var otherCategory = false
    @State private var otherText = ""
    @State private var materialOptions = false
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    private var kind: AssetKind? { m.kind }
    private var recording: Bool { rec.state == .recording }
    private var idle: Bool { rec.state == .idle }

    var body: some View {
        ZStack {
            ARViewHost(model: m, showCoverage: m.showsCoverage)
                .ignoresSafeArea()
                .onTapGesture(coordinateSpace: .local) { p in m.tapped(p) }
            if showCrosshair { Crosshair().ignoresSafeArea() }
            if m.showsCoverage, recording, let h = rec.hud.hintScreen {
                HintArrow(direction: h, behind: rec.hud.hintBehind)
            }
            VStack(spacing: 10) {
                CaptureTopBar(title: title, subtitle: subtitle, recording: recording, elapsed: rec.hud.elapsed, onClose: onClose)
                HStack(alignment: .top) {
                    if let p = problem { ProblemLine(text: p.text, severe: p.severe) { rec.clearMessage() } }
                    Spacer(minLength: 0)
                    VStack(spacing: 10) {
                        RoundIcon(systemImage: "questionmark") { help = true }
                        RoundIcon(systemImage: "square.grid.3x3", active: m.meshOn) { m.toggleMesh() }
                        RoundIcon(systemImage: "map", active: m.mapOn) { m.mapOn.toggle() }
                        if rec.hud.room != nil {
                            RoundIcon(systemImage: overlay.visible ? "eye" : "eye.slash", active: overlay.visible) { overlay.visible.toggle() }
                        }
                    }
                }
                if m.mapOn || (kind == .room && recording && overlay.visible) {
                    HStack {
                        Spacer()
                        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                            MiniMap(overlay: overlay, camera: rec.session?.currentFrame?.camera.transform,
                                    points: m.mapPoints, gaps: m.gaps, expanded: $m.mapExpanded)
                        }
                    }
                }
                Spacer()
                panel
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .onReceive(tick) { _ in m.tick() }
        .sheet(isPresented: $help) { HelpSheet(kind: kind, osmo: m.osmo != nil) }
        .alert("Other fixture", isPresented: $otherCategory) {
            TextField("e.g. doorbell", text: $otherText)
            Button("Use") {
                let c = otherText.trimmingCharacters(in: .whitespaces).lowercased()
                if !c.isEmpty { m.setFixtureCategory(c) }
                otherText = ""
            }
            Button("Cancel", role: .cancel) { otherText = "" }
        }
    }

    // MARK: header

    private var title: String {
        guard let kind else { return "Quick scan" }
        if m.osmo != nil { return "Osmo 360" }
        switch kind {
        case .room: return "Room scan"
        case .object: return "Object scan"
        case .fixture: return "Fixtures"
        case .photos: return "Placement photos"
        case .material: return "Material sample"
        default: return kind.label
        }
    }

    private var subtitle: String? {
        if let p = m.project {
            return kind == .room || kind == .material || kind == nil ? p.name : "\(p.name) · next: \(namer.name)"
        }
        return "Saved to the Library"
    }

    private var showCrosshair: Bool {
        guard idle, m.saved == nil else { return false }
        switch kind {
        case .object: return true
        case .fixture: return rec.reloc != .relocalizing
        case .material: return material.origin == nil
        default: return false
        }
    }

    /// The single most important problem right now, in plain words.
    private var problem: (text: String, severe: Bool)? {
        let h = rec.hud
        if let msg = h.message { return (msg, true) }
        if rec.state == .finishing { return nil }
        if !h.trackingOK && h.tracking != "—" && rec.reloc != .relocalizing { return (Self.trackingWords(h.tracking), false) }
        if recording && !h.depthLive { return ("LiDAR depth isn't arriving", true) }
        if h.tooFast && m.osmo == nil { return ("Too fast: slow down", true) }
        if h.hot { return ("Phone is getting hot", false) }
        if h.lowLight { return ("Low light: add light if you can", false) }
        return nil
    }

    static func trackingWords(_ t: String) -> String {
        let l = t.lowercased()
        if l.contains("initializing") { return "Starting: move the phone slowly" }
        if l.contains("excessivemotion") { return "Too fast: slow down" }
        if l.contains("insufficientfeatures") { return "Aim at something with more detail" }
        if l.contains("relocalizing") { return "Point back at where you were" }
        if l.contains("notavailable") { return "Tracking lost" }
        return "Tracking is weak"
    }

    // MARK: bottom card

    @ViewBuilder private var panel: some View {
        if rec.state == .finishing {
            Card {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(rec.hud.saving ?? "Saving…").font(.headline)
                }
            }
        } else if let s = m.saved, idle {
            SavedCard(take: s, anotherTitle: anotherTitle, onAnother: { m.another() }, onDone: onClose, onRetake: { m.retake() }) {
                if kind == .object {
                    Text("Small or detailed object? Object Capture handles those much better than LiDAR.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button {
                        m.releaseCamera()
                        onDetailedScan(s.folder, s.name)
                    } label: {
                        Label("Add fine detail (Object Capture, ~2 min)", systemImage: "camera.viewfinder")
                            .font(.callout.weight(.semibold))
                    }
                    .disabled(!DetailedScanModel.isSupported)
                }
            }
        } else if idle && rec.reloc == .relocalizing {
            Card {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Finding your place in \(m.anchorName ?? "the room scan")…").font(.headline)
                }
                Text("Point the phone at part of the room you already scanned and move it slowly. This lines this capture up with the room.")
                    .font(.callout)
                Button("Skip: save it unaligned") { rec.skipRelocalization() }.font(.callout.weight(.semibold))
            }
        } else {
            switch kind {
            case .room: roomPanel
            case .object: objectPanel
            case .fixture: fixturePanel
            case .material: materialPanel
            case .photos:
                if let o = m.osmo {
                    OsmoPanel(osmo: o, remote: o.remote, recording: recording, canStart: !startBlocked,
                              onStart: { m.start() }, onSave: { m.save() })
                } else {
                    photosPanel
                }
            default: quickPanel
            }
        }
    }

    private var anotherTitle: String {
        switch kind {
        case .room: return "Scan again"
        case .object: return "Next object"
        case .fixture: return "Next fixture"
        case .material: return "Next material"
        case .photos: return "More photos"
        default: return "New scan"
        }
    }

    private var startBlocked: Bool { !rec.canStart }

    // Quick scan

    @ViewBuilder private var quickPanel: some View {
        Card {
            if recording {
                HStack(spacing: 18) {
                    stat(String(format: "%.0f%%", rec.hud.coverage * 100), "covered")
                    stat("\(rec.hud.stills)", "photos (auto)")
                    stat(timeString(rec.hud.elapsed), "time")
                }
                SpeedBar(ang: rec.hud.angSpeed, lin: rec.hud.linSpeed)
                BigButton(title: "Stop & save", systemImage: "stop.fill", color: .green) { m.save() }
            } else {
                GuideText(step: nil, title: "Quick scan",
                          detail: "Records video, LiDAR depth and photos (taken automatically) while you move slowly around. Dots turn green where it's well covered.")
                BigButton(title: "Start recording", systemImage: "record.circle", color: .red, enabled: !startBlocked) { m.start() }
            }
        }
    }

    // Room

    @ViewBuilder private var roomPanel: some View {
        Card {
            if recording {
                let walls = overlay.segments.filter { $0.kind == "wall" }.count
                GuideText(step: nil, title: walls == 0 ? "Point at a wall" : "Walk along every wall",
                          detail: "Each wall gets a white outline when it's found. Doors show orange, windows blue. Finish when every wall has an outline.")
                HStack(spacing: 18) {
                    stat("\(walls)", walls == 1 ? "wall found" : "walls found")
                    stat(timeString(rec.hud.elapsed), "time")
                }
                SpeedBar(ang: rec.hud.angSpeed, lin: rec.hud.linSpeed)
                BigButton(title: "Finish & save room", systemImage: "checkmark", color: .green) { m.save() }
            } else {
                GuideText(step: nil, title: "How to scan the room", detail: "")
                VStack(alignment: .leading, spacing: 6) {
                    numbered(1, "Stand near a wall, phone upright at chest height.")
                    numbered(2, "Press Start, then walk slowly along the walls, pointing the phone at them.")
                    numbered(3, "Outlines appear on walls, doors and windows as they're found.")
                    numbered(4, "When every wall is outlined, press Finish. Takes 1–3 minutes.")
                }
                BigButton(title: "Start room scan", systemImage: "record.circle", color: .red, enabled: !startBlocked) { m.start() }
            }
        }
    }

    // Object

    @ViewBuilder private var objectPanel: some View {
        Card {
            if recording {
                GuideText(step: "2 of 2", title: "Walk all the way around it",
                          detail: "Slowly, close enough that it fills a good part of the screen. Then once more from lower down. The coloured mesh shows what's been captured.")
                SpeedBar(ang: rec.hud.angSpeed, lin: rec.hud.linSpeed)
                BigButton(title: "Finish & save", systemImage: "checkmark", color: .green) { m.save() }
            } else {
                GuideText(step: nil, title: "What is it?", detail: "")
                TextField("e.g. Desk lamp", text: $m.typedName)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                if DetailedScanModel.isSupported {
                    Text("Detailed scan: Apple Object Capture, about 2 minutes. Fine detail and real textures.")
                        .font(.callout)
                    BigButton(title: "Start detailed scan", systemImage: "camera.viewfinder", color: .red) {
                        if let d = m.prepareDetailed() { onDetailedScan(d.folder, d.name) }
                    }
                    SmallButton(title: "Quick LiDAR scan instead", systemImage: "record.circle") { if !startBlocked { m.start() } }
                    Text("LiDAR is coarse (a few cm) but quick, and places the object in the room. Fine for big furniture.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Aim the + at it, then press Start and walk around it. The object is cut out of the scan later.")
                        .font(.callout)
                    BigButton(title: "Start scan", systemImage: "record.circle", color: .red, enabled: !startBlocked) { m.start() }
                }
            }
        }
    }

    // Fixture

    @ViewBuilder private var fixturePanel: some View {
        Card {
            if recording {
                GuideText(step: "2 of 2", title: "Take 2 photos of the \(fixture.category)",
                          detail: "One close-up and one showing where it is in the room. Optional: tap two opposite edges on screen to measure it.")
                HStack {
                    Text("Photos: \(rec.hud.stills)").font(.headline.monospacedDigit())
                        .foregroundStyle(rec.hud.stills >= 2 ? .green : .primary)
                    Spacer()
                    if let l = fixture.length {
                        Text(String(format: "Size %.1f cm", l * 100)).font(.headline.monospacedDigit())
                        Button("Redo") { fixture.clearMeasure() }.font(.callout)
                    } else if fixture.measureA != nil {
                        Text("Now tap the opposite edge").font(.caption)
                    }
                }
                HStack(spacing: 12) {
                    ShutterButton(count: rec.hud.stills) { rec.takeStill() }
                    BigButton(title: "Save \(namer.name)", systemImage: "checkmark", color: .green) { m.save() }
                }
            } else {
                GuideText(step: "1 of 2", title: "Which fixture?",
                          detail: "Fixtures are small things fixed to a wall or ceiling. Mark each one separately.")
                ChoiceChips(items: FixtureTool.categories, selection: fixture.category, extra: "Other…",
                            onSelect: { m.setFixtureCategory($0) }, onExtra: { otherCategory = true })
                Text("Aim the + at the middle of it.").font(.callout)
                BigButton(title: "Place \(fixture.category) here", systemImage: "plus.viewfinder", enabled: !startBlocked) { m.placeFixture() }
            }
        }
    }

    // Photos

    @ViewBuilder private var photosPanel: some View {
        Card {
            if recording {
                GuideText(step: nil, title: "\(rec.hud.stills) photo\(rec.hud.stills == 1 ? "" : "s")",
                          detail: "Each photo is saved with where you took it from.")
                HStack(spacing: 12) {
                    ShutterButton(count: rec.hud.stills) { rec.takeStill() }
                    BigButton(title: "Save photos", systemImage: "checkmark", color: .green, enabled: rec.hud.stills > 0) { m.save() }
                }
            } else {
                GuideText(step: nil, title: "Placement photos",
                          detail: "Ordinary photos of the room, each saved with where you stood. Useful for comparing the rebuilt room with reality.")
                BigButton(title: "Start taking photos", systemImage: "camera", enabled: !startBlocked) { m.start() }
            }
        }
    }

    // Material

    @ViewBuilder private var materialPanel: some View {
        Card {
            if recording {
                HStack(alignment: .center, spacing: 12) {
                    MaterialDial(tool: material)
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("Angles \(material.covered.count)/\(MaterialTool.binCount)").font(.headline.monospacedDigit())
                                .foregroundStyle(material.covered.count >= MaterialTool.goodCount ? .green : .primary)
                            if let d = material.distance {
                                Text(String(format: "%.0f cm", d * 100)).font(.headline.monospacedDigit())
                                    .foregroundStyle(d > material.near && d < material.far ? .green : .orange)
                            }
                        }
                        Text(material.hint).font(.callout)
                    }
                }
                let enough = material.covered.count >= MaterialTool.goodCount
                BigButton(title: enough ? "Save sample" : "Save sample (\(MaterialTool.goodCount) angles recommended)",
                          systemImage: "checkmark", color: enough ? .green : .gray) { m.save() }
            } else if material.origin == nil {
                GuideText(step: "1 of 3", title: "What material is it?", detail: "")
                TextField("e.g. Oak floor", text: $m.typedName)
                    .textFieldStyle(.roundedBorder)
                    .submitLabel(.done)
                DisclosureGroup("Options", isExpanded: $materialOptions) { materialOptionsView }
                    .font(.callout)
                Text("Aim the + at a flat, evenly lit patch, then press Select.").font(.callout)
                BigButton(title: "Select surface", systemImage: "scope") { m.selectMaterialAtCentre() }
            } else {
                GuideText(step: "2 of 3", title: "The green square is your sample",
                          detail: "Press Start, then hold the phone at each ball around the square, aimed at it. The phone buzzes when an angle is done.")
                HStack(spacing: 8) {
                    SmallButton(title: "Move it", systemImage: "arrow.counterclockwise") { material.reset() }
                    BigButton(title: "Start sample", systemImage: "record.circle", color: .red, enabled: !startBlocked) { m.start() }
                }
            }
        }
    }

    @ViewBuilder private var materialOptionsView: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("It's on the", selection: $material.appliesTo) {
                ForEach(MaterialTool.targets, id: \.self) { Text($0.capitalized).tag($0) }
            }
            Picker("Pattern direction", selection: $material.grain) {
                Text("None").tag("none")
                Text("Left–right").tag("u")
                Text("Up–down").tag("v")
            }
            Picker("Sample size", selection: $material.size) {
                Text("30 cm").tag(Float(0.30))
                Text("60 cm").tag(Float(0.60))
                Text("1.2 m").tag(Float(1.20))
            }
            Toggle("Flash the torch (shiny surfaces)", isOn: $material.useTorch)
        }
        .padding(.top, 6)
    }

    // MARK: helpers

    private func stat(_ v: String, _ l: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(v).font(.headline.monospacedDigit())
            Text(l).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func numbered(_ n: Int, _ t: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "\(n).circle.fill").foregroundStyle(.blue)
            Text(t).font(.callout).fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Top-down dial of the nine viewing positions around a material sample: centre = overhead, ring =
/// the eight sides. Green = done, yellow = next, white dot = where the phone is now.
struct MaterialDial: View {
    @ObservedObject var tool: MaterialTool
    var body: some View {
        Canvas { ctx, size in
            let c = CGPoint(x: size.width / 2, y: size.height / 2)
            let R = min(size.width, size.height) / 2 - 2, r0 = R * 0.33
            func color(_ b: Int) -> Color {
                tool.covered.contains(b) ? .green : b == tool.next ? .yellow : .white.opacity(0.25)
            }
            for s in 0..<8 {
                let a0 = -Double(s) * .pi / 4, a1 = a0 - .pi / 4
                var p = Path()
                p.addArc(center: c, radius: R, startAngle: .radians(a0), endAngle: .radians(a1), clockwise: true)
                p.addArc(center: c, radius: r0 + 2, startAngle: .radians(a1), endAngle: .radians(a0), clockwise: false)
                p.closeSubpath()
                ctx.fill(p, with: .color(color(s + 1)))
                ctx.stroke(p, with: .color(.black.opacity(0.5)), lineWidth: 1)
            }
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - r0, y: c.y - r0, width: 2 * r0, height: 2 * r0)), with: .color(color(0)))
            if let az = tool.camAz, let t = tool.camTilt {
                let rr = min(1, t / 65) * Double(R)
                let a = -az * .pi / 180
                let p = CGPoint(x: c.x + CGFloat(cos(a) * rr), y: c.y + CGFloat(sin(a) * rr))
                ctx.fill(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(.white))
                ctx.stroke(Path(ellipseIn: CGRect(x: p.x - 5, y: p.y - 5, width: 10, height: 10)), with: .color(.black), lineWidth: 1.5)
            }
        }
        .frame(width: 84, height: 84)
    }
}

/// ARSCNView host. Creating it hooks the scene up and starts the camera; removing it pauses the session.
struct ARViewHost: UIViewRepresentable {
    let model: ARCaptureModel
    let showCoverage: Bool

    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(frame: .zero)
        v.automaticallyUpdatesLighting = false
        v.rendersCameraGrain = false
        v.rendersMotionBlur = false
        v.preferredFramesPerSecond = 30           // UI only; capture runs at the camera's rate
        v.scene = SCNScene()
        v.scene.rootNode.addChildNode(context.coordinator.cloud)
        model.attach(v)
        context.coordinator.start()
        return v
    }

    func updateUIView(_ v: ARSCNView, context: Context) {
        context.coordinator.cloud.isHidden = !showCoverage
        model.rec.viewSize = v.bounds.size
    }

    static func dismantleUIView(_ v: ARSCNView, coordinator: Coordinator) {
        coordinator.stop()
        coordinator.recorder.pause()
    }

    func makeCoordinator() -> Coordinator { Coordinator(recorder: model.rec) }

    /// Refreshes the coverage dots while recording.
    final class Coordinator {
        let recorder: ARRecorder
        let cloud = SCNNode()
        private var timer: Timer?
        private var busy = false

        init(recorder: ARRecorder) { self.recorder = recorder }

        func start() {
            timer = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: true) { [weak self] _ in self?.refresh() }
        }

        func stop() {
            timer?.invalidate()
            timer = nil
        }

        private func refresh() {
            guard !busy, !cloud.isHidden else { return }
            if recorder.state != .recording {
                if cloud.geometry != nil, recorder.state == .idle { cloud.geometry = nil }
                return
            }
            busy = true
            recorder.coverageGeometry { [weak self] g in
                self?.cloud.geometry = g
                self?.busy = false
            }
        }
    }
}
