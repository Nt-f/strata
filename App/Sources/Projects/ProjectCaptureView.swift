import ARKit
import SceneKit
import StrataCore
import SwiftUI

/// Hands out a fresh asset folder each time a recorder starts while a project capture screen is open.
final class AssetNamer: ObservableObject {
    let project: ProjectItem
    let kind: AssetKind
    @Published var name: String { didSet { lock.lock(); lockedName = name; lock.unlock() } }
    /// Optional stem override (fixtures are named after their category: "Vent 2").
    var stem: String? { didSet { lock.lock(); lockedStem = stem; lock.unlock() } }
    // copies readable from any thread (recorders ask for folders from main or their own queues)
    private let lock = NSLock()
    private var lockedName = ""
    private var lockedStem: String?

    init(project: ProjectItem, kind: AssetKind) {
        self.project = project
        self.kind = kind
        name = ProjectStore.shared.nextName(in: project, stem: kind.stem)
        lockedName = name
    }

    func install() {
        CaptureStore.shared.setAssetProvider { [weak self] in
            guard let self else { return nil }
            self.lock.lock()
            let t = self.lockedName.trimmingCharacters(in: .whitespaces), stem = self.lockedStem
            self.lock.unlock()
            let n = t.isEmpty ? ProjectStore.shared.nextName(in: self.project, stem: stem ?? self.kind.stem) : t
            return ProjectStore.shared.newAsset(in: self.project, kind: self.kind, name: n)
        }
    }

    func uninstall() { CaptureStore.shared.setAssetProvider(nil) }

    /// After a recording: reconcile project.json and propose the next name.
    func advance() {
        ProjectStore.shared.reconcile(project)
        ProjectStore.shared.refresh()
        name = ProjectStore.shared.nextName(in: project, stem: stem ?? kind.stem)
    }
}

/// Full-screen capture for one project asset kind.
struct ProjectCaptureView: View {
    let project: ProjectItem
    let kind: AssetKind
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject var settings: SettingsStore
    @StateObject private var namer: AssetNamer
    @State private var detailed: (folder: URL, name: String)?

    init(project: ProjectItem, kind: AssetKind) {
        self.project = project
        self.kind = kind
        _namer = StateObject(wrappedValue: AssetNamer(project: project, kind: kind))
    }

    var body: some View {
        ZStack(alignment: .topLeading) {
            Group {
                switch kind {
                case .reference: ProCaptureView()
                case .rig: RigCaptureView()
                default:
                    if let d = detailed {
                        DetailedScanScreen(folder: d.folder, name: d.name) { detailed = nil }
                    } else {
                        ProjectARView(project: project, kind: kind, namer: namer) { f, n in detailed = (f, n) }
                    }
                }
            }
            if detailed == nil {
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.title).symbolRenderingMode(.hierarchical)
            }
            .padding(.leading, 14).padding(.top, 4)
            }
        }
        .background(Color.black)
        .onAppear { namer.install() }
        .onDisappear {
            namer.uninstall()
            ProjectStore.shared.reconcile(project)
            ProjectStore.shared.refresh()
        }
    }
}

/// AR capture of a posed asset (room, object, fixture, photos, material) into the project frame.
struct ProjectARView: View {
    let project: ProjectItem
    let kind: AssetKind
    @ObservedObject var namer: AssetNamer
    var onDetailedScan: (URL, String) -> Void = { _, _ in }
    @EnvironmentObject var settings: SettingsStore
    @StateObject private var rec = ARRecorder()
    @StateObject private var object = ObjectTool()
    @StateObject private var fixture = FixtureTool()
    @StateObject private var material = MaterialTool()
    @StateObject private var overlay = RoomOverlay()
    @State private var anchorName: String?
    @State private var customCategory = ""
    @State private var lastSaved: String?
    @State private var takeReport: QualityReport?
    @State private var lastFolder: URL?
    @State private var toast: (text: String, ok: Bool)?
    @State private var savedObject: (folder: URL, name: String)?
    private let tick = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    init(project: ProjectItem, kind: AssetKind, namer: AssetNamer, onDetailedScan: @escaping (URL, String) -> Void = { _, _ in }) {
        self.project = project
        self.kind = kind
        self.namer = namer
        self.onDetailedScan = onDetailedScan
    }

    private var profile: ARProfile {
        switch kind {
        case .room: return .room
        case .object: return .object
        case .fixture: return .fixture
        case .photos: return .photos
        case .material: return .material
        default: return .standard
        }
    }

    var body: some View {
        ZStack {
            ARViewContainer(recorder: rec, showCoverage: rec.settings.coverageOverlay && kind != .fixture && kind != .photos)
                .ignoresSafeArea()
                .onTapGesture(coordinateSpace: .local) { p in tapped(p) }
            if (kind == .fixture && rec.state == .idle) || (kind == .object && object.seed == nil) {
                Image(systemName: "plus").font(.system(size: 34, weight: .light)).foregroundStyle(.yellow)
                    .shadow(color: .black, radius: 2).allowsHitTesting(false).ignoresSafeArea()
            }
            VStack(spacing: 8) {
                topBar
                HStack(alignment: .top) {
                    StatusStrip(items: chips)
                    Spacer(minLength: 0)
                    ARSideHUD(rec: rec, overlay: overlay, legendKind: kind.rawValue)
                }
                relocBanner
                if let t = toast {
                    Label(t.text, systemImage: t.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .font(.headline).padding(.horizontal, 14).padding(.vertical, 10)
                        .background((t.ok ? Color.green : Color.red).opacity(0.9), in: Capsule())
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
                if rec.state == .finishing {
                    HStack(spacing: 8) { ProgressView().tint(.white); Text(rec.hud.saving ?? "Saving…").font(.callout.bold()) }
                        .padding(10).background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 10))
                }
                if let m = rec.hud.message {
                    Text(m).font(.footnote).padding(8).background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                        .onTapGesture { rec.clearMessage() }
                }
                if let r = takeReport, rec.state == .idle {
                    VStack(alignment: .leading, spacing: 6) {
                        QualityCard(report: r)
                        HStack {
                            if r.grade == "C" || r.grade == "D" || r.grade == "F", let f = lastFolder {
                                Button("Delete & retake", role: .destructive) {
                                    if let a = CaptureStore.shared.asset(for: f) { ProjectStore.shared.deleteAsset(project, id: a.id) }
                                    withAnimation { takeReport = nil }
                                    lastSaved = nil
                                }
                                .buttonStyle(.bordered)
                            }
                            Spacer()
                            Button("Keep") { withAnimation { takeReport = nil } }.buttonStyle(.borderedProminent)
                        }
                    }
                    .padding(10)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                toolPanel
                bottomBar
            }
            .padding(.horizontal, 12)
            .padding(.top, 36)
            .padding(.bottom, 8)
        }
        .onAppear(perform: setUp)
        .onReceive(tick) { _ in onTick() }
    }

    // MARK: setup

    private func setUp() {
        rec.profile = profile
        rec.settings = settings.s
        if let a = ProjectStore.shared.anchorMap(for: project), kind.isPosed {
            rec.anchorMap = a.map
            anchorName = project.manifest?.assets.first { $0.id == a.id }?.name ?? a.id
        }
        rec.onWillFinish = { [object, fixture, material, weak rec] folder, frame in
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
        rec.onFinished = { folder in
            let saved = CaptureStore.shared.asset(for: folder)?.name ?? folder.lastPathComponent
            lastSaved = saved
            lastFolder = folder
            showToast(rec.hud.message == nil ? "Saved \(saved)" : "Saved \(saved), with problems (see below)", ok: rec.hud.message == nil)
            if kind == .object {
                savedObject = (folder, saved)
                object.reset()
            }
            if rec.profile.recordsStream {
                DispatchQueue.global(qos: .userInitiated).async {
                    let r = QualityStore.report(for: folder)
                    DispatchQueue.main.async { withAnimation { takeReport = r } }
                }
            }
            if kind == .fixture { fixture.reset() }
            namer.advance()
            if kind == .fixture { namer.name = ProjectStore.shared.nextName(in: project, stem: fixture.category.capitalized) }
        }
        if kind == .fixture {
            namer.stem = fixture.category.capitalized
            namer.name = ProjectStore.shared.nextName(in: project, stem: fixture.category.capitalized)
        }
        // tool nodes live in the AR scene
        DispatchQueue.main.async {
            guard let root = rec.view?.scene.rootNode else { return }
            for n in [object.node, fixture.node, material.node] where n.parent == nil { root.addChildNode(n) }
        }
    }

    private func showToast(_ text: String, ok: Bool) {
        withAnimation { toast = (text, ok) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5) { withAnimation { if toast?.text == text { toast = nil } } }
    }

    /// Why record can't start right now, in words (nil when it can).
    private var blockedReason: String? {
        guard rec.state == .idle else { return nil }
        if rec.reloc == .relocalizing { return "Still aligning with the room scan: point at an area you scanned, or tap Record without aligning." }
        if kind == .material && material.origin == nil { return "First tap the material sample on screen." }
        return nil
    }

    private func onTick() {
        if let root = rec.view?.scene.rootNode {
            for n in [object.node, fixture.node, material.node] where n.parent == nil { root.addChildNode(n) }
        }
        switch kind {
        case .object: object.refit(rec.view)
        case .material:
            if let t = rec.session?.currentFrame?.camera.transform { material.update(camera: t, recording: rec.state == .recording) }
        default: break
        }
    }

    private func tapped(_ p: CGPoint) {
        switch kind {
        case .object: if rec.state == .idle { savedObject = nil; object.tap(rec.view, at: p) }
        case .material: if rec.state == .idle { material.tap(rec.view, at: p) }
        case .fixture:
            // after placing, taps mark the two edges for the size
            if rec.state == .recording { fixture.measureTap(rec.view, at: p) }
        default: break
        }
    }

    // MARK: pieces

    private var topBar: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.caption).foregroundStyle(.secondary)
                if rec.state == .recording {
                    Label("\(namer.name) · \(timeString(rec.hud.elapsed))", systemImage: "record.circle")
                        .foregroundStyle(.red).font(.headline.monospacedDigit())
                } else {
                    TextField(kind.title + " name", text: $namer.name)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 220)
                }
            }
            Spacer()
            Text(kind.title).font(.caption.bold()).padding(6).background(.blue.opacity(0.6), in: Capsule())
        }
        .padding(.leading, 40)
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private var chips: [Chip] {
        var c: [Chip] = []
        let h = rec.hud
        c.append(Chip(text: h.trackingOK ? "Tracking" : StatusStrip.words(h.tracking), color: h.trackingOK ? .green : .orange))
        c.append(Chip(text: h.depthLive ? "LiDAR" : "LiDAR not working", color: h.depthLive ? .green : .red))
        switch rec.reloc {
        case .aligned: c.append(Chip(text: "In room frame", color: .green))
        case .skipped: c.append(Chip(text: "Own frame (not aligned)", color: .orange))
        case .relocalizing: c.append(Chip(text: "Aligning…", color: .yellow))
        case .none: if kind != .room { c.append(Chip(text: "No room anchor yet", color: .gray)) }
        }
        if h.tooFast { c.append(Chip(text: "Too fast: slow down", color: .red)) }
        if h.hot { c.append(Chip(text: "Thermal: \(h.thermal)", color: .red)) }
        if let r = h.room { c.append(Chip(text: r, color: .teal)) }
        switch h.mapping {
        case "mapped": c.append(Chip(text: "Map: ready", color: .green))
        case "extending": c.append(Chip(text: "Map: extending", color: .yellow))
        case "limited", "notAvailable": c.append(Chip(text: "Map not ready: keep moving", color: .yellow))
        default: break
        }
        if let s = lastSaved, rec.state == .idle { c.append(Chip(text: "Saved \(s)", color: .blue)) }
        return c
    }

    @ViewBuilder private var relocBanner: some View {
        if rec.reloc == .relocalizing {
            VStack(spacing: 6) {
                Text("Aligning to \(anchorName ?? "the room scan")").font(.headline)
                Text("Point the phone at an area you covered in the room scan and move slowly.")
                    .font(.caption).multilineTextAlignment(.center)
                Button("Record without aligning") { rec.skipRelocalization() }.font(.caption.bold())
            }
            .padding(10)
            .background(.yellow.opacity(0.25), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder private var toolPanel: some View {
        switch kind {
        case .object: objectPanel
        case .fixture: fixturePanel
        case .material: materialPanel
        case .room: roomPanel
        case .photos:
            card {
                if rec.state == .recording {
                    GuideText(step: "2 of 2", title: "Take the photos", detail: "Press the shutter (left) for each photo. Each is placed in the room. Press stop when done.")
                } else {
                    GuideText(step: "1 of 2", title: "Press record", detail: blockedReason ?? "Then use the shutter for each placement photo.")
                }
            }
        default: EmptyView()
        }
    }

    private func card<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 8) { c() }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    @ViewBuilder private var roomPanel: some View {
        if rec.state == .idle {
            card { GuideText(step: "1 of 2", title: "Stand in the room and press record",
                             detail: "This scan becomes the project's frame: everything else lines up to it.") }
        } else if rec.state == .recording {
            card {
                GuideText(step: "2 of 2", title: rec.hud.mapping == "mapped" ? "Looking good: finish the walls" : "Walk along every wall",
                          detail: "Slowly, phone at chest height. White outlines appear on walls as RoomPlan finds them; doors are orange, windows blue. Stop when every wall is outlined.")
                HStack(spacing: 6) {
                    Circle().fill(rec.hud.mapping == "mapped" ? .green : .yellow).frame(width: 10, height: 10)
                    Text(rec.hud.mapping == "mapped" ? "Map ready: you can stop any time" : "Keep moving: map still building").font(.caption.bold())
                }
            }
        }
    }

    private var objectPanel: some View {
        card {
            if let s = savedObject, rec.state == .idle {
                GuideText(step: nil, title: "\(s.name) saved",
                          detail: "Placement and LiDAR shape are stored. For fine surface detail, do a detailed scan now (Apple Object Capture, about a minute).")
                HStack {
                    Button { onDetailedScan(s.folder, s.name) } label: {
                        Label("Detailed scan", systemImage: "camera.viewfinder").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(!DetailedScanModel.isSupported)
                    Button("Next object") { savedObject = nil }.buttonStyle(.bordered).controlSize(.large)
                }
            } else if rec.state == .recording {
                GuideText(step: "3 of 3", title: "Walk all the way around it",
                          detail: "Arm's length, slowly, then once lower. Cyan = surface scanned so far. Press stop when it's covered.")
                HStack {
                    if let d = object.dimsText { Text(d).font(.headline.monospacedDigit()) }
                    Spacer()
                    if object.meshTriangles > 0 { Text("\(object.meshTriangles) triangles").font(.caption.monospacedDigit()).foregroundStyle(.cyan) }
                }
            } else if object.seed == nil {
                GuideText(step: "1 of 3", title: "Aim the + at the object", detail: "Pick what it is, then tap Select (or tap the object on screen).")
                categoryPicker(ObjectTool.categories, selection: object.category) { object.setCategory($0) }
                Button {
                    if let v = rec.view { object.tap(v, at: CGPoint(x: v.bounds.midX, y: v.bounds.midY)) }
                    if object.seed == nil { rec.hud_message("Nothing under the + : move closer or aim at the object itself") }
                } label: { Label("Select", systemImage: "scope").frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent).controlSize(.large)
            } else {
                GuideText(step: "2 of 3", title: object.box == nil ? "Finding the object…" : "Yellow box = what gets saved",
                          detail: object.box == nil ? "Move a little so the LiDAR sees it." : "If the box is wrong, Reselect. Otherwise press record.")
                HStack {
                    if let d = object.dimsText { Text(d).font(.headline.monospacedDigit()) }
                    Spacer()
                    Button("Reselect") { object.reset() }.buttonStyle(.bordered)
                }
                categoryPicker(ObjectTool.categories, selection: object.category) { object.setCategory($0) }
            }
        }
    }

    private var fixturePanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            categoryPicker(FixtureTool.categories, selection: fixture.category) { c in
                fixture.category = c
                if rec.state == .idle {
                    namer.stem = c.capitalized
                    namer.name = ProjectStore.shared.nextName(in: project, stem: c.capitalized)
                }
            }
            HStack {
                TextField("Other category", text: $customCategory).textFieldStyle(.roundedBorder).frame(maxWidth: 160)
                Button("Use") {
                    let c = customCategory.trimmingCharacters(in: .whitespaces).lowercased()
                    guard !c.isEmpty else { return }
                    fixture.category = c
                    namer.stem = c.capitalized
                    if rec.state == .idle { namer.name = ProjectStore.shared.nextName(in: project, stem: c.capitalized) }
                }.disabled(customCategory.isEmpty)
            }
            if rec.state == .idle {
                step(1, done: true, "Type: \(fixture.category)")
                step(2, done: false, rec.canStart ? "Aim the + at the middle of the \(fixture.category) and press Place" : "Wait for alignment with the room…")
            } else {
                step(1, done: true, "Placed \(namer.name)")
                HStack {
                    step(2, done: fixture.length != nil, fixture.length.map { String(format: "Size %.1f cm", $0 * 100) }
                         ?? (fixture.measureA == nil ? "Size: tap one edge of it" : "Size: now tap the opposite edge"))
                    if fixture.measureA != nil { Button("Redo") { fixture.clearMeasure() }.font(.caption) }
                }
                step(3, done: rec.hud.stills >= 2, "Photos \(min(rec.hud.stills, 2))/2: one close-up, one showing where it sits (shutter)")
                step(4, done: false, "Press Save fixture. Size and photos are optional.")
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func step(_ n: Int, done: Bool, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "\(n).circle").foregroundStyle(done ? .green : .white)
            Text(text).font(.callout)
        }
    }

    /// Places the fixture at the screen-centre crosshair and starts its short recording.
    private func placeFixture() {
        guard rec.state == .idle, rec.canStart, let v = rec.view else { return }
        let c = CGPoint(x: v.bounds.midX, y: v.bounds.midY)
        guard fixture.place(v, at: c) else { rec.hud_message("Nothing found under the + : move closer or aim at a surface"); return }
        namer.stem = fixture.category.capitalized
        rec.settings = settings.s
        rec.start(name: namer.name)
    }

    private var materialPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                TextField("Label (e.g. oak floor)", text: $material.label).textFieldStyle(.roundedBorder)
                Picker("Applies to", selection: $material.appliesTo) {
                    ForEach(MaterialTool.targets, id: \.self) { Text($0.capitalized).tag($0) }
                }
            }
            .disabled(rec.state != .idle)
            Picker("Grain", selection: $material.grain) {
                Text("No grain").tag("none")
                Text("Grain ↔").tag("u")
                Text("Grain ↕").tag("v")
            }
            .pickerStyle(.segmented)
            .disabled(rec.state != .idle)
            HStack {
                Picker("Sample", selection: $material.size) {
                    Text("30 cm").tag(Float(0.30))
                    Text("60 cm").tag(Float(0.60))
                    Text("1.2 m").tag(Float(1.20))
                }
                .pickerStyle(.segmented)
                Toggle("Torch", isOn: $material.useTorch).font(.caption).fixedSize()
            }
            .disabled(rec.state != .idle)
            HStack(alignment: .center, spacing: 10) {
                if material.origin != nil { MaterialDial(tool: material) }
                VStack(alignment: .leading, spacing: 4) {
                    if material.origin != nil {
                        HStack {
                            Text("Angles \(material.covered.count)/\(MaterialTool.binCount)").font(.headline.monospacedDigit())
                                .foregroundStyle(material.covered.count >= MaterialTool.goodCount ? .green : .primary)
                            if let d = material.distance {
                                let ok = d > material.near && d < material.far
                                Text(String(format: "%.0f cm", d * 100)).foregroundStyle(ok ? .green : .orange).font(.headline.monospacedDigit())
                            }
                        }
                    }
                    Text(rec.state == .recording || material.origin == nil ? material.hint : "Press record, then visit the balls")
                        .font(.callout)
                }
            }
        }
        .padding(10)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
    }

    private func categoryPicker(_ items: [String], selection: String, set: @escaping (String) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(items, id: \.self) { c in
                    Button(c.capitalized) { set(c) }
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background((c == selection ? Color.blue : Color.gray).opacity(0.7), in: Capsule())
                        .foregroundStyle(.white)
                }
                if !items.contains(selection) {
                    Text(selection.capitalized).font(.caption.weight(.semibold))
                        .padding(.horizontal, 8).padding(.vertical, 4).background(Color.blue.opacity(0.7), in: Capsule())
                }
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            if rec.state == .recording && profile.recordsStream {
                HStack(spacing: 10) {
                    Text("Speed").font(.caption2.bold()).foregroundStyle(.secondary)
                    SpeedBar(ang: rec.hud.angSpeed, lin: rec.hud.linSpeed)
                    Text("\(rec.hud.stills) photos").font(.caption.monospacedDigit())
                }
            } else if rec.state == .recording {
                stat("\(rec.hud.stills)", "photos")
            }
            HStack {
                Button { rec.takeStill() } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "camera.aperture").font(.title2).frame(width: 54, height: 54)
                            .background(Circle().stroke(.white.opacity(0.5), lineWidth: 3))
                        Text("Photo").font(.caption2)
                    }
                }
                .disabled(rec.state != .recording)
                .opacity(rec.state == .recording ? 1 : 0.3)
                Spacer()
                if kind == .fixture {
                    if rec.state == .idle {
                        Button { placeFixture() } label: { Label("Place", systemImage: "plus.viewfinder").font(.headline) }
                            .buttonStyle(.borderedProminent)
                            .disabled(!rec.canStart)
                    } else {
                        Button { fixture.freeze(); rec.stop() } label: { Label("Save fixture", systemImage: "checkmark").font(.headline) }
                            .buttonStyle(.borderedProminent).tint(.green)
                            .disabled(rec.state != .recording)
                    }
                } else {
                    RecordButton(recording: rec.state == .recording, busy: rec.state == .finishing) {
                        if rec.state == .idle {
                            if let why = blockedReason { rec.hud_message(why); return }
                            guard rec.canStart else { return }
                            savedObject = nil
                            rec.settings = settings.s
                            rec.materialTorch = kind == .material && material.useTorch
                            rec.start(name: namer.name)
                        } else {
                            if kind == .material { material.freeze() }
                            rec.stop()
                        }
                    }
                    .opacity(rec.canStart || rec.state != .idle ? 1 : 0.4)
                }
                Spacer()
                Color.clear.frame(width: 54, height: 54)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private func stat(_ v: String, _ l: String) -> some View {
        VStack(spacing: 0) {
            Text(v).font(.headline.monospacedDigit())
            Text(l).font(.caption2).foregroundStyle(.secondary)
        }
    }
}
