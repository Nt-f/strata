import ARKit
import RoomPlan
import AVFoundation
import Combine
import Foundation
import SceneKit
import StrataCore
import UIKit

struct ARHUD: Equatable {
    var mapping = ""            // world-map status (room profile): notAvailable / limited / extending / mapped
    var tracking = "—"
    var trackingOK = false
    var depthLive = false
    var fps = 0.0
    var frames = 0
    var depthFrames = 0
    var stills = 0
    var dropped = 0
    var elapsed = 0.0
    var angSpeed = 0.0
    var linSpeed = 0.0
    var tooFast = false
    var lux = 0.0
    var lowLight = false
    var thermal = "nominal"
    var hot = false
    var freeGB = 0.0
    var minutesLeft = 0.0
    var coverage = 0.0
    var cells = 0
    var stillProgress = 0.0
    var hintScreen: CGPoint? = nil      // unit vector on screen (x right, y down) toward under-covered area
    var hintBehind = false
    var loopPrompt = false
    var room: String? = nil
    var resolution = ""
    var exposureLocked = false
    var message: String? = nil
    var saving: String? = nil           // finishing step shown while state == .finishing
}

/// What an AR recording is for. Project assets use a profile; quick captures use `.standard`.
enum ARProfile: String {
    case standard, room, object, photos, fixture, material

    /// Records the continuous frame stream (video + per-frame depth); photos/fixtures record stills only.
    var recordsStream: Bool { self != .photos && self != .fixture }

    /// Profile overrides on top of the user's settings.
    func apply(_ base: CaptureSettings) -> CaptureSettings {
        var s = base
        switch self {
        case .standard: break
        case .room:
            s.roomPlan = true; s.saveWorldMap = true; s.sceneMesh = true
        case .object:
            s.streamFormat = .hd1440p60; s.roomPlan = false; s.saveWorldMap = false; s.sceneMesh = true
            s.autoStills = true; s.stillStrideCm = 8; s.stillStrideDeg = 8
        case .photos, .fixture:
            s.roomPlan = false; s.saveWorldMap = false; s.sceneMesh = true; s.autoStills = false
        case .material:
            s.streamFormat = .uhd4k30; s.roomPlan = false; s.saveWorldMap = false; s.sceneMesh = false
            s.autoStills = true; s.stillStrideCm = 3; s.stillStrideDeg = 6
            s.lockExposure = true; s.lockWhiteBalance = true; s.coverageOverlay = false
        }
        return s
    }
}

/// Relocalization against a project's anchor world map.
enum Reloc: Equatable { case none, relocalizing, aligned, skipped }

/// AR mode: ARKit world tracking + LiDAR, recording the full frame stream, depth, auto stills,
/// scene mesh, world map and (optionally) RoomPlan in one session.
final class ARRecorder: NSObject, ObservableObject, ARSessionDelegate {
    enum State { case idle, recording, finishing }

    @Published private(set) var state: State = .idle
    @Published private(set) var hud = ARHUD()
    @Published private(set) var lastCapture: URL?
    @Published private(set) var reloc: Reloc = .none

    private var _settings = CaptureSettings()
    /// The user's settings with the profile's overrides applied.
    var settings: CaptureSettings {
        get { _settings }
        set { _settings = profile.apply(newValue) }
    }
    var profile: ARProfile = .standard { didSet { _settings = profile.apply(_settings) } }
    /// Project anchor: when set, the session starts from this map and recording waits for relocalization.
    var anchorMap: ARWorldMap?
    /// Called on the recorder queue just before the final capture.json is written (write extra files here).
    var onWillFinish: ((URL, ARFrame?) -> Void)?
    /// Called on the main thread when a recording starts, with its folder.
    var onStarted: ((URL) -> Void)?
    /// Called on the main thread when a recording is sealed.
    var onFinished: ((URL) -> Void)?
    /// Live RoomPlan model while recording with RoomPlan (main thread).
    var onRoomUpdate: ((CapturedRoom) -> Void)?
    /// Each saved still's camera transform (main thread): photo markers in the scene + haptic.
    var onStill: ((simd_float4x4) -> Void)?
    private var saveWarnings: [String] = []      // q only
    private var room0 = false                     // q only: this take ran RoomPlan
    /// Material mode: frames per torch phase (on N frames, off N frames).
    var torchPeriod = 12
    /// Material mode: alternate the torch while recording (off = ambient-light capture).
    var materialTorch = false

    weak var view: ARSCNView?
    var session: ARSession? { view?.session }

    let q = DispatchQueue(label: "strata.ar.delegate", qos: .userInteractive)
    private let covQ = DispatchQueue(label: "strata.ar.coverage", qos: .utility)

    // recording state (touched on q only)
    private var recording = false
    private var folder: URL?
    private var log: CaptureLog?
    private var video: VideoWriter?
    private var framesFile: AppendFile?
    private var depthWriter: DepthStreamWriter?
    private var stillsFile: AppendFile?
    private var stillDepth: DepthStreamWriter?
    private var smoothDepthWriter: DepthStreamWriter?
    private var featuresFile: AppendFile?
    private let imu = IMULogger()
    private var imuOn = false
    private var featureCount = 0
    private var camState: (iso: Double, wb: [Double], lens: Double, eto: Double)?
    private var frameIndex = 0
    private var stillIndex = 0
    private var motion = MotionTracker()
    private var trigger = StillTrigger()
    private var lastDepth: (i: Int, t: Double, frame: DepthFrame)?
    private var hiResInFlight = false
    private var hiResWorks = true
    private var startT: Double?
    private var startDate = Date()
    private var startPose: Pose?
    private var pathLength = 0.0
    private var lastNearStart = 0.0
    private var lastPose: Pose?
    private var lastCoverageT = 0.0
    private var lastHudT = 0.0
    private var fpsCounter: (t: Double, n: Int) = (0, 0)
    private var fps = 0.0
    private var iso: Double?
    private var lastIsoT = 0.0
    private var waitForRoom = false
    private var currentFormat: ARConfiguration.VideoFormat?
    private var resolutionWarned = false
    private var depthMissingLogged = false
    private var sawRelocalizing = false
    private var normalSince: Double?
    private var relocAligned = false
    private var torchOn = false
    private var torchLastToggle = -100
    private var torchEverActive = false
    private var torchError: String?

    // coverage (covQ)
    let coverage = CoverageMap(voxel: 0.08, wantDirections: 5)
    private var coverageCells = 0
    private var coverageFrac = 0.0
    private var hint: Vec3?

    private var room: RoomRecorder?
    private let sizeLock = NSLock()
    private var _viewSize = CGSize(width: 390, height: 844)
    /// Set by the view on layout (main thread); read on the AR queue.
    var viewSize: CGSize {
        get { sizeLock.lock(); defer { sizeLock.unlock() }; return _viewSize }
        set { sizeLock.lock(); _viewSize = newValue; sizeLock.unlock() }
    }
    private var thermalObs: NSObjectProtocol?
    private let haptic = UINotificationFeedbackGenerator()
    private var lastHaptic = 0.0

    // MARK: session

    func makeConfig() -> ARWorldTrackingConfiguration {
        let c = ARWorldTrackingConfiguration()
        c.worldAlignment = .gravity
        c.planeDetection = []
        c.environmentTexturing = .none
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics.insert(.sceneDepth) }
        if settings.recordSmoothedDepth, ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
            c.frameSemantics.insert(.smoothedSceneDepth)
        }
        if settings.sceneMesh, ARWorldTrackingConfiguration.supportsSceneReconstruction(.mesh) { c.sceneReconstruction = .mesh }
        var fmt: ARConfiguration.VideoFormat?
        switch settings.streamFormat {
        case .uhd4k30: fmt = ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution
        case .hiResStills: fmt = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing
        case .hd1440p60:
            fmt = ARWorldTrackingConfiguration.supportedVideoFormats
                .filter { $0.framesPerSecond >= 60 && $0.captureDevicePosition == .back }
                .max { $0.imageResolution.width * $0.imageResolution.height < $1.imageResolution.width * $1.imageResolution.height }
        }
        if let fmt { c.videoFormat = fmt }
        currentFormat = c.videoFormat
        c.isAutoFocusEnabled = !settings.lockFocus
        if profile == .object, ARWorldTrackingConfiguration.supportsSceneReconstruction(.meshWithClassification) {
            c.sceneReconstruction = .meshWithClassification     // lets the box fitter ignore walls/ceiling
        }
        if let m = anchorMap { c.initialWorldMap = m }
        return c
    }

    func startPreview() {
        guard let session else { return }
        session.delegate = self
        session.delegateQueue = q
        let cfg = makeConfig()
        let hasMap = cfg.initialWorldMap != nil
        q.async { self.sawRelocalizing = false; self.normalSince = nil; self.relocAligned = false }
        DispatchQueue.main.async { if self.state == .idle { self.reloc = hasMap ? .relocalizing : .none } }
        session.run(cfg, options: [.resetTracking, .removeExistingAnchors])
        if thermalObs == nil {
            thermalObs = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: nil) { [weak self] _ in
                let s = ProcessInfo.processInfo.thermalState
                self?.q.async { self?.log?.write("thermal state -> \(ARRecorder.thermalName(s))") }
            }
        }
    }

    func pause() {
        if state == .recording { stop() }
        session?.pause()
    }

    static func thermalName(_ s: ProcessInfo.ThermalState) -> String {
        switch s {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    // MARK: recording

    /// Record without waiting for relocalization (the asset is then stored in its own frame).
    func skipRelocalization() {
        if reloc == .relocalizing { reloc = .skipped }
    }

    var canStart: Bool { state == .idle && reloc != .relocalizing }

    func start(name: String) {
        guard state == .idle, reloc != .relocalizing, let session else { return }
        let folder: URL
        do { folder = try CaptureStore.shared.newCapture(name: name) } catch {
            publish { $0.message = "Cannot create capture folder: \(error.localizedDescription)" }
            return
        }
        let aligned = reloc == .aligned
        CaptureStore.shared.updateAsset(folder) { $0.relocalized = aligned }
        UIApplication.shared.isIdleTimerDisabled = true
        haptic.prepare()
        let s = settings
        lockCamera(s.lockExposure, s.lockWhiteBalance)
        q.async {
            self.folder = folder
            self.log = CaptureLog(folder)
            self.log?.write("start: \(UIDevice.current.model) \(Self.deviceId()) iOS \(UIDevice.current.systemVersion), format \(self.currentFormat.map { "\(Int($0.imageResolution.width))x\(Int($0.imageResolution.height))@\($0.framesPerSecond)" } ?? "?")")
            self.frameIndex = 0
            self.stillIndex = 0
            self.motion = MotionTracker()
            self.trigger = StillTrigger(stride: s.stillStrideCm / 100, strideAngle: s.stillStrideDeg * .pi / 180)
            self.startT = nil
            self.startDate = Date()
            self.startPose = nil
            self.pathLength = 0
            self.lastPose = nil
            self.hiResInFlight = false
            self.hiResWorks = true
            self.resolutionWarned = false
            self.depthMissingLogged = false
            self.torchOn = false
            self.torchLastToggle = -100
            self.torchEverActive = false
            self.torchError = nil
            self.log?.write("profile \(self.profile.rawValue), relocalization: \(aligned ? "aligned to project anchor" : (self.anchorMap == nil ? "no anchor" : "skipped"))")
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent("stream"), withIntermediateDirectories: true)
            try? FileManager.default.createDirectory(at: folder.appendingPathComponent("stills"), withIntermediateDirectories: true)
            self.framesFile = AppendFile(folder.appendingPathComponent("stream/frames.jsonl"), label: "frames")
            self.depthWriter = s.recordDepth ? DepthStreamWriter(url: folder.appendingPathComponent("stream/depth.bin")) : nil
            self.stillsFile = AppendFile(folder.appendingPathComponent("stills/stills.jsonl"), label: "stills")
            self.stillDepth = DepthStreamWriter(url: folder.appendingPathComponent("stills/depth.bin"))
            self.smoothDepthWriter = s.recordSmoothedDepth ? DepthStreamWriter(url: folder.appendingPathComponent("stream/depth_smooth.bin")) : nil
            self.featuresFile = s.recordFeatures ? AppendFile(folder.appendingPathComponent("stream/features.bin"), label: "features") : nil
            self.featureCount = 0
            if s.recordIMU {
                self.imu.start(url: folder.appendingPathComponent("stream/imu.bin"))
                self.imuOn = true
            }
            self.writeMeta(final: false)
            self.waitForRoom = s.roomPlan
            self.recording = true
            self.covQ.async { self.coverage.removeAll() }
            // the first hi-res frame after a session start can carry a bad pose (iOS 26.0): take one and discard it
            do { session.captureHighResolutionFrame { _, err in
                self.q.async { if let err { self.hiResWorks = false; self.log?.write("hi-res stills unavailable: \(err.localizedDescription); promoting stream frames instead") } }
            } }
        }
        if s.roomPlan, RoomRecorder.isSupported {
            let r = RoomRecorder(arSession: session)
            r.onStart = { [weak self] in self?.roomStarted() }
            r.onStatus = { [weak self] msg in self?.publish { $0.room = msg } }
            r.onRoom = { [weak self] room in self?.onRoomUpdate?(room) }
            room = r
            r.start()
        } else if s.roomPlan {
            q.async { self.waitForRoom = false; self.log?.write("RoomPlan not supported on this device") }
        }
        DispatchQueue.main.async { self.state = .recording; self.onStarted?(folder) }
    }

    private func roomStarted() {
        // RoomPlan reconfigures the shared session; put depth and our delegate back.
        guard let session else { return }
        if settings.roomPlanRestoreDepth, let cfg = session.configuration as? ARWorldTrackingConfiguration,
           ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth), !cfg.frameSemantics.contains(.sceneDepth) {
            cfg.frameSemantics.insert(.sceneDepth)
            session.run(cfg)
            q.async { self.log?.write("RoomPlan started; re-enabled sceneDepth on its configuration") }
        }
        if session.delegate !== self {
            q.async { self.log?.write("RoomPlan replaced the session delegate; restoring it") }
            session.delegate = self
            session.delegateQueue = q
        }
        q.asyncAfter(deadline: .now() + 0.5) { self.waitForRoom = false }
    }

    func stop() {
        guard state == .recording else { return }
        DispatchQueue.main.async { self.state = .finishing }
        let session = self.session
        let room = self.room
        self.room = nil
        let hadRoom = room != nil
        q.async {
            self.recording = false
            self.room0 = hadRoom
            let folder = self.folder
            let group = DispatchGroup()
            self.saveWarnings = []
            // every finishing step is bounded: a callback that never fires must not hang the save
            func bounded(_ what: String, _ seconds: Double, _ body: (@escaping () -> Void) -> Void) {
                group.enter()
                let lock = NSLock()
                var left = false
                let t0 = Date()
                let leave = {
                    lock.lock(); defer { lock.unlock() }
                    guard !left else { return }
                    left = true
                    self.q.async { self.log?.write(String(format: "%@ finished in %.1f s", what, Date().timeIntervalSince(t0))) }
                    group.leave()
                }
                // the timer runs off `q`, so it fires even if `q` is busy
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds) {
                    lock.lock(); let pending = !left; lock.unlock()
                    if pending {
                        self.q.async { self.saveWarnings.append("\(what) timed out after \(Int(seconds)) s"); self.log?.write("\(what) timed out after \(Int(seconds)) s; saving without it") }
                        Diagnostics.log("save: \(what) timed out")
                    }
                    leave()
                }
                body(leave)
            }
            if let v = self.video {
                self.publish { $0.saving = "Finishing video…" }
                bounded("video", 30) { leave in v.finish { leave() } }
            }
            self.framesFile?.close()
            self.depthWriter?.close()
            self.smoothDepthWriter?.close()
            self.featuresFile?.close()
            if self.imuOn { self.log?.write(self.imu.stop()); self.imuOn = false }
            self.log?.write("feature points logged: \(self.featureCount)")
            self.log?.write("stop: \(self.frameIndex) frames, \(self.video?.dropped ?? 0) dropped, \(self.depthWriter?.count ?? 0) depth, \(self.stillIndex) stills")
            if self.profile == .material { self.setTorch(false) }
            if let folder, [.standard, .room, .object].contains(self.profile), let frame = session?.currentFrame {
                self.publish { $0.saving = "Exporting LiDAR mesh…" }
                let meshes = frame.anchors.compactMap { $0 as? ARMeshAnchor }
                if !meshes.isEmpty {
                    try? FileManager.default.createDirectory(at: folder.appendingPathComponent("mesh"), withIntermediateDirectories: true)
                    if let r = try? MeshExporter.export(anchors: meshes, to: folder.appendingPathComponent("mesh/mesh.ply")) {
                        self.log?.write("mesh: \(r.vertices) vertices, \(r.faces) faces")
                    }
                }
            }
            if let folder, self.settings.saveWorldMap, let session {
                self.publish { $0.saving = "Saving world map…" }
                if let st = session.currentFrame?.worldMappingStatus, st != .mapped {
                    self.saveWarnings.append("world map wasn't fully mapped when you stopped; other assets may align slowly (walk the room longer next time)")
                }
                bounded("world map", 15) { leave in
                session.getCurrentWorldMap { map, err in
                    if let map, let d = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true) {
                        try? d.write(to: folder.appendingPathComponent("worldmap.arworldmap"))
                    } else if let err {
                        self.q.async { self.log?.write("world map: \(err.localizedDescription)") }
                    }
                    leave()
                }
                }
            }
            if let room, let folder {
                self.publish { $0.saving = "Building room model (RoomPlan)…" }
                bounded("RoomPlan", RoomRecorder.buildLimit + 30) { leave in
                    room.stop(exportTo: folder.appendingPathComponent("room")) { msg in
                        self.q.async {
                            self.log?.write("room: \(msg)")
                            if msg.contains("saved the live model") {
                                self.saveWarnings.append("Room model saved from the live scan (Apple's final clean-up didn't finish); walls and doors are as you saw them")
                            }
                        }
                        leave()
                    }
                }
            }
            group.notify(queue: self.q) {
                self.publish { $0.saving = "Sealing capture…" }
                // stills may still be encoding: give them a moment, then seal the bundle
                self.q.asyncAfter(deadline: .now() + 1.0) {
                    self.stillsFile?.close()
                    self.stillDepth?.close()
                    if let e = self.video?.error { self.log?.write("video writer error: \(e.localizedDescription)"); self.saveWarnings.append("video: \(e.localizedDescription)") }
                    if self.room0, let folder, !FileManager.default.fileExists(atPath: folder.appendingPathComponent("room/room.json").path) {
                        self.saveWarnings.append("RoomPlan model missing: this room can't anchor the project; scan the room again")
                    }
                    let warnings = self.saveWarnings
                    if let folder { self.onWillFinish?(folder, session?.currentFrame) }
                    self.writeMeta(final: true)
                    self.log?.close()
                    self.video = nil
                    self.framesFile = nil
                    self.depthWriter = nil
                    self.smoothDepthWriter = nil
                    self.featuresFile = nil
                    self.stillsFile = nil
                    self.stillDepth = nil
                    self.log = nil
                    CaptureStore.shared.refresh()
                    DispatchQueue.main.async {
                        self.lastCapture = folder
                        self.hud.saving = nil
                        if !warnings.isEmpty { self.hud.message = "Saved with problems: " + warnings.joined(separator: "; ") }
                        self.state = .idle
                        if let folder { self.onFinished?(folder) }
                        UIApplication.shared.isIdleTimerDisabled = false
                        self.lockCamera(false, false)
                    }
                }
            }
        }
    }

    /// Manual still (shutter button).
    func takeStill(source: String = "manual") {
        q.async { if self.recording { self.captureStill(source: source) } }
    }

    private func lockCamera(_ exposure: Bool, _ wb: Bool) {
        guard let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera else { return }
        do {
            try dev.lockForConfiguration()
            if exposure, dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            else if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if wb, dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
            else if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
            dev.unlockForConfiguration()
        } catch {
            q.async { self.log?.write("camera lock failed: \(error.localizedDescription)") }
        }
        publish { $0.exposureLocked = exposure }
    }

    // MARK: frames

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let t = frame.timestamp
        let cam = frame.camera
        let pose = Pose(columnMajor: ARRecorder.flat(cam.transform))
        let trackOK: Bool
        let track: Track
        switch cam.trackingState {
        case .normal: track = .normal; trackOK = true
        case .notAvailable: track = .notAvailable; trackOK = false
        case .limited(let r):
            trackOK = false
            switch r {
            case .initializing: track = .limited("initializing")
            case .relocalizing: track = .limited("relocalizing")
            case .excessiveMotion: track = .limited("excessiveMotion")
            case .insufficientFeatures: track = .limited("insufficientFeatures")
            @unknown default: track = .limited("unknown")
            }
        }
        motion.update(t: t, pose: pose)
        if anchorMap != nil && !relocAligned { updateReloc(track: track, ok: trackOK, t: t) }
        if t - fpsCounter.t >= 1 {
            fps = Double(fpsCounter.n) / max(1e-3, t - fpsCounter.t)
            fpsCounter = (t, 0)
        }
        fpsCounter.n += 1
        if recording, let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera {
            let g = dev.deviceWhiteBalanceGains
            camState = (Double(dev.iso), [Double(g.redGain), Double(g.greenGain), Double(g.blueGain)],
                        Double(dev.lensPosition), Double(dev.exposureTargetOffset))
            iso = Double(dev.iso)
        } else if t - lastIsoT > 1, let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera {
            iso = Double(dev.iso)
            lastIsoT = t
        }

        var depthFrame: DepthFrame?
        if let sd = frame.sceneDepth {
            depthFrame = DepthFrame(depth: sd.depthMap, confidence: sd.confidenceMap)
        }

        if recording && !waitForRoom && profile.recordsStream {
            record(frame: frame, t: t, pose: pose, track: track, trackOK: trackOK, depth: depthFrame)
        } else if let d = depthFrame {
            lastDepth = (frameIndex, t, d)           // stills-only profiles: depth for the next still
        }
        if recording, let d = depthFrame, t - lastCoverageT > 0.1 {
            lastCoverageT = t
            feedCoverage(depth: d, camera: cam, pose: pose)
        }
        if t - lastHudT > 0.1 {
            lastHudT = t
            updateHUD(frame: frame, pose: pose, track: track, trackOK: trackOK, depth: depthFrame != nil)
        }
    }

    private func record(frame: ARFrame, t: Double, pose: Pose, track: Track, trackOK: Bool, depth: DepthFrame?) {
        guard let folder else { return }
        let res = frame.camera.imageResolution
        let w = Int(res.width), h = Int(res.height)
        if video == nil {
            let fps = Double(currentFormat?.framesPerSecond ?? 30)
            do {
                video = try VideoWriter(url: folder.appendingPathComponent("stream/rgb.mov"), width: w, height: h,
                                        fps: fps, bitsPerPixel: settings.videoQuality.bitsPerPixel)
                log?.write("video: \(w)x\(h) @ \(fps) fps, \(settings.videoQuality.rawValue)")
            } catch {
                log?.write("video writer failed: \(error.localizedDescription)")
                return
            }
            startT = t
            startPose = pose
            lastNearStart = t
        }
        guard let video else { return }
        if w != video.width || h != video.height {
            if !resolutionWarned { log?.write("stream resolution changed to \(w)x\(h) (was \(video.width)x\(video.height)); frames dropped"); resolutionWarned = true }
            return
        }
        guard video.append(frame.capturedImage, time: t) else { return }
        let i = frameIndex
        frameIndex += 1
        if let depth, let dw = depthWriter {
            dw.write(index: i, t: t, frame: depth)
            lastDepth = (i, t, depth)
        } else if depthWriter != nil && !depthMissingLogged {
            log?.write("frame \(i): no sceneDepth")
            depthMissingLogged = true
        }
        var smooth = false
        if let sw = smoothDepthWriter, let sd = frame.smoothedSceneDepth,
           let df = DepthFrame(depth: sd.depthMap, confidence: sd.confidenceMap) {
            sw.write(index: i, t: t, frame: df)
            smooth = true
        }
        var nFeat: Int?
        if let ff = featuresFile, let fp = frame.rawFeaturePoints {
            let pts = fp.points
            var xyz = [Float]()
            xyz.reserveCapacity(pts.count * 3)
            for p in pts { xyz.append(p.x); xyz.append(p.y); xyz.append(p.z) }
            ff.append(FeatureRecord.encode(frame: UInt32(i), t: t, ids: fp.identifiers, xyz: xyz))
            nFeat = pts.count
            featureCount += pts.count
        }
        var torchReq: Int?, torchLevel: Double?, settling = false
        if profile == .material && materialTorch {
            let want = (i / max(1, torchPeriod)) % 2 == 0
            if want != torchOn || i == 0 { setTorch(want); torchOn = want; torchLastToggle = i }
            torchReq = torchOn ? 1 : 0
            settling = i - torchLastToggle < 3
            if let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera, dev.hasTorch {
                torchLevel = Double(dev.torchLevel)
                if dev.isTorchActive { torchEverActive = true }
            }
        }
        let K = ARRecorder.intrinsics(frame.camera.intrinsics)
        let le = frame.lightEstimate
        let cs = camState
        let rec = FrameRecord(i: i, t: t, pose: pose, K: K, w: w, h: h, track: track,
                              exposure: frame.camera.exposureDuration, iso: cs?.iso ?? iso, ev: Double(frame.camera.exposureOffset),
                              lux: le.map { Double($0.ambientIntensity) }, kelvin: le.map { Double($0.ambientColorTemperature) },
                              hasDepth: depth != nil && depthWriter != nil, angSpeed: motion.angSpeed, linSpeed: motion.linSpeed,
                              wbGains: cs?.wb, lensPosition: cs?.lens, exposureTargetOffset: cs?.eto,
                              hasSmoothDepth: smooth, features: nFeat)
        var line = rec
        line.torch = torchReq; line.torchLevel = torchLevel; line.torchSettling = settling
        framesFile?.append(line.jsonLine)

        if let lp = lastPose { pathLength += pose.distance(to: lp) }
        lastPose = pose
        if let sp = startPose, pose.distance(to: sp) < 1.0 { lastNearStart = t }

        if settings.autoStills, !hiResInFlight,
           trigger.shouldFire(t: t, pose: pose, tracking: trackOK, angSpeed: motion.angSpeed, linSpeed: motion.linSpeed) {
            trigger.didFire(t: t, pose: pose)
            if hiResWorks {
                captureStill(source: "arkit-hires")
            } else {
                promoteStill(frame: frame, t: t, pose: pose, track: track, depth: depth)
            }
        }
    }

    private func captureStill(source: String) {
        guard let session, !hiResInFlight else { return }
        hiResInFlight = true
        session.captureHighResolutionFrame { [weak self] frame, err in
            guard let self else { return }
            self.q.async {
                self.hiResInFlight = false
                guard self.recording, let frame else {
                    if let err { self.log?.write("hi-res still failed: \(err.localizedDescription)") }
                    return
                }
                let cam = frame.camera
                let pose = Pose(columnMajor: ARRecorder.flat(cam.transform))
                let track: Track = { if case .normal = cam.trackingState { return .normal }; return .limited("hires") }()
                var depth: DepthFrame?
                if let sd = frame.sceneDepth { depth = DepthFrame(depth: sd.depthMap, confidence: sd.confidenceMap) }
                else if let ld = self.lastDepth, abs(ld.t - frame.timestamp) < 0.05 { depth = ld.frame }
                self.saveStill(buffer: frame.capturedImage, t: frame.timestamp, pose: pose, K: ARRecorder.intrinsics(cam.intrinsics),
                               w: Int(cam.imageResolution.width), h: Int(cam.imageResolution.height), track: track,
                               exposure: cam.exposureDuration, depth: depth, source: source)
                let tr = cam.transform
                DispatchQueue.main.async { self.onStill?(tr) }
            }
        }
    }

    private func promoteStill(frame: ARFrame, t: Double, pose: Pose, track: Track, depth: DepthFrame?) {
        let cam = frame.camera
        saveStill(buffer: frame.capturedImage, t: t, pose: pose, K: ARRecorder.intrinsics(cam.intrinsics),
                  w: Int(cam.imageResolution.width), h: Int(cam.imageResolution.height), track: track,
                  exposure: cam.exposureDuration, depth: depth, source: "stream")
        let tr = cam.transform
        DispatchQueue.main.async { self.onStill?(tr) }
    }

    private func saveStill(buffer: CVPixelBuffer, t: Double, pose: Pose, K: [Double], w: Int, h: Int, track: Track,
                           exposure: Double, depth: DepthFrame?, source: String) {
        guard let folder else { return }
        let i = stillIndex
        let fmt = settings.stillFormat
        let file = String(format: "%06d.", i) + fmt.ext
        let url = folder.appendingPathComponent("stills").appendingPathComponent(file)
        let rec = StillRecord(i: i, file: file, t: t, pose: pose, K: K, w: w, h: h, track: track, exposure: exposure,
                              iso: iso, hasDepth: depth != nil, source: source)
        let accepted = StillEncoder.shared.encodeAsync(buffer, format: fmt, to: url) { [weak self] err in
            guard let self else { return }
            self.q.async {
                if let err { self.log?.write("still \(i) encode failed: \(err.localizedDescription)"); return }
                self.stillsFile?.append(rec.jsonLine)
            }
        }
        guard accepted else { log?.write("still skipped: encoder busy"); return }
        stillIndex += 1
        if let depth { stillDepth?.write(index: i, t: t, frame: depth) }
        // no buzz for an Osmo shot: the phone may be on the camera's pole, mid-exposure
        if settings.haptics, source != "osmo" { DispatchQueue.main.async { UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.5) } }
    }

    // MARK: coverage

    private func feedCoverage(depth: DepthFrame, camera: ARCamera, pose: Pose) {
        let K = ARRecorder.intrinsics(camera.intrinsics)
        let sx = Double(depth.width) / Double(camera.imageResolution.width)
        let sy = Double(depth.height) / Double(camera.imageResolution.height)
        let fx = K[0] * sx, fy = K[1] * sy, cx = K[2] * sx, cy = K[3] * sy
        var pts: [Vec3] = []
        pts.reserveCapacity(800)
        let step = 6
        for y in stride(from: step / 2, to: depth.height, by: step) {
            for x in stride(from: step / 2, to: depth.width, by: step) {
                guard depth.conf(x: x, y: y) >= 2 else { continue }
                let d = Double(depth.metres(x: x, y: y))
                guard d > 0.15, d < 5 else { continue }
                // ARKit camera axes: +x right, +y up, looking down -z (image v grows downward)
                let xc = (Double(x) + 0.5 - cx) / fx * d
                let yc = -(Double(y) + 0.5 - cy) / fy * d
                let zc = -d
                let m = pose.m
                pts.append(Vec3(m[0] * xc + m[1] * yc + m[2] * zc + m[3],
                                m[4] * xc + m[5] * yc + m[6] * zc + m[7],
                                m[8] * xc + m[9] * yc + m[10] * zc + m[11]))
            }
        }
        let camPos = pose.translation
        covQ.async {
            self.coverage.insert(points: pts, camera: camPos)
            self.coverageCells = self.coverage.cells.count
            if self.coverageCells % 4 == 0 || Int.random(in: 0..<5) == 0 {
                self.coverageFrac = self.coverage.coverage
                self.hint = self.coverage.hint(from: camPos)
            }
        }
    }

    /// Point cloud of coverage cells for the overlay, coloured red → yellow → green by score.
    func coverageGeometry(_ done: @escaping (SCNGeometry?) -> Void) {
        covQ.async {
            let cells = self.coverage.cells
            guard !cells.isEmpty else { DispatchQueue.main.async { done(nil) }; return }
            var verts: [SCNVector3] = []
            var cols: [SIMD4<Float>] = []
            verts.reserveCapacity(cells.count)
            cols.reserveCapacity(cells.count)
            for (k, c) in cells.prefix(250_000) {
                let p = self.coverage.center(of: k)
                verts.append(SCNVector3(Float(p.x), Float(p.y), Float(p.z)))
                let s = Float(self.coverage.score(c))
                cols.append(s < 0.5 ? SIMD4(1, s * 2, 0.1, 0.85) : SIMD4((1 - s) * 2, 1, 0.2, 0.85))
            }
            let vs = SCNGeometrySource(vertices: verts)
            let cd = cols.withUnsafeBufferPointer { Data(buffer: $0) }
            let cs = SCNGeometrySource(data: cd, semantic: .color, vectorCount: cols.count, usesFloatComponents: true,
                                       componentsPerVector: 4, bytesPerComponent: 4, dataOffset: 0, dataStride: 16)
            let idx = (0..<UInt32(verts.count)).map { $0 }
            let el = SCNGeometryElement(data: idx.withUnsafeBufferPointer { Data(buffer: $0) }, primitiveType: .point,
                                        primitiveCount: verts.count, bytesPerIndex: 4)
            el.pointSize = 7
            el.minimumPointScreenSpaceRadius = 2
            el.maximumPointScreenSpaceRadius = 9
            let g = SCNGeometry(sources: [vs, cs], elements: [el])
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.isDoubleSided = true
            g.materials = [m]
            DispatchQueue.main.async { done(g) }
        }
    }

    // MARK: HUD

    private func updateHUD(frame: ARFrame, pose: Pose, track: Track, trackOK: Bool, depth: Bool) {
        let free = Double(CaptureStore.freeBytes)
        let bytesPerMin: Double = {
            guard let f = currentFormat else { return 1e9 }
            let px = Double(f.imageResolution.width * f.imageResolution.height)
            return px * Double(f.framesPerSecond) * settings.videoQuality.bitsPerPixel / 8 * 60 + (settings.recordDepth ? 60 * 60 * 90_000 : 0)
        }()
        let thermal = ProcessInfo.processInfo.thermalState
        let lux = Double(frame.lightEstimate?.ambientIntensity ?? 1000)
        let tooFast = motion.angSpeed > 0.9 || motion.linSpeed > 0.7
        var hintScreen: CGPoint?
        var behind = false
        if let h = hint {
            let view = viewSize
            let target = pose.translation + h * 2.0
            let tc = pose.rigidInverse
            let zc = tc.m[8] * target.x + tc.m[9] * target.y + tc.m[10] * target.z + tc.m[11]
            behind = zc > 0
            let p = frame.camera.projectPoint(SIMD3<Float>(Float(target.x), Float(target.y), Float(target.z)),
                                              orientation: .portrait, viewportSize: view)
            var dx = Double(p.x - view.width / 2), dy = Double(p.y - view.height / 2)
            if behind { dx = -dx; dy = -dy }
            let l = (dx * dx + dy * dy).squareRoot()
            if l > 1 { hintScreen = CGPoint(x: dx / l, y: dy / l) }
        }
        let rec = recording
        let elapsed = rec ? Date().timeIntervalSince(startDate) : 0
        let loop = rec && pathLength > 12 && frame.timestamp - lastNearStart > 60
        let cov = coverageFrac, cells = coverageCells
        let n = frameIndex, nd = depthWriter?.count ?? 0, ns = stillIndex, dr = video?.dropped ?? 0
        let progress = trigger.progress(pose: pose)
        let fps = self.fps
        let mapping: String = {
            guard profile == .room || settings.saveWorldMap else { return "" }
            switch frame.worldMappingStatus {
            case .notAvailable: return "notAvailable"
            case .limited: return "limited"
            case .extending: return "extending"
            case .mapped: return "mapped"
            @unknown default: return ""
            }
        }()
        let res = currentFormat.map { "\(Int($0.imageResolution.width))×\(Int($0.imageResolution.height))·\($0.framesPerSecond)" } ?? ""
        if rec && tooFast && settings.haptics && frame.timestamp - lastHaptic > 1.5 {
            lastHaptic = frame.timestamp
            DispatchQueue.main.async { self.haptic.notificationOccurred(.warning) }
        }
        publish {
            $0.mapping = mapping
            $0.tracking = track.string
            $0.trackingOK = trackOK
            $0.depthLive = depth
            $0.fps = fps
            $0.frames = n
            $0.depthFrames = nd
            $0.stills = ns
            $0.dropped = dr
            $0.elapsed = elapsed
            $0.angSpeed = self.motion.angSpeed
            $0.linSpeed = self.motion.linSpeed
            $0.tooFast = tooFast && self.settings.speedWarnings
            $0.lux = lux
            $0.lowLight = lux < 120
            $0.thermal = ARRecorder.thermalName(thermal)
            $0.hot = thermal == .serious || thermal == .critical
            $0.freeGB = free / 1e9
            $0.minutesLeft = free / bytesPerMin
            $0.coverage = cov
            $0.cells = cells
            $0.stillProgress = min(1, progress)
            $0.hintScreen = rec ? hintScreen : nil
            $0.hintBehind = behind
            $0.loopPrompt = loop
            $0.resolution = res
        }
    }

    private func publish(_ change: @escaping (inout ARHUD) -> Void) {
        DispatchQueue.main.async {
            var h = self.hud
            change(&h)
            if h != self.hud { self.hud = h }
        }
    }

    func clearMessage() { hud.message = nil }
    func hud_message(_ m: String) { hud.message = m }

    // MARK: metadata

    private func writeMeta(final: Bool) {
        guard let folder else { return }
        let f = currentFormat
        var meta: [String: Any] = [
            "format": "strata-capture", "version": 1,
            "app": AppInfo.version, "device": ARRecorder.deviceId(),
            "os": "iOS \(UIDevice.current.systemVersion)", "mode": "ar",
            "name": folder.lastPathComponent, "started": ISO8601DateFormatter().string(from: startDate),
            "settings": settings.asJSONObject,
            "exposure_locked": settings.lockExposure, "white_balance_locked": settings.lockWhiteBalance,
            "room": settings.roomPlan, "mesh": settings.sceneMesh, "profile": profile.rawValue,
        ]
        if final {
            meta["duration_s"] = Date().timeIntervalSince(startDate)
            meta["stream"] = [
                "w": video?.width ?? Int(f?.imageResolution.width ?? 0), "h": video?.height ?? Int(f?.imageResolution.height ?? 0),
                "fps": f?.framesPerSecond ?? 0, "codec": "hevc", "frames": frameIndex,
                "dropped": video?.dropped ?? 0, "depth_frames": depthWriter?.count ?? 0,
            ] as [String: Any]
            meta["stills"] = ["count": stillIndex, "format": settings.stillFormat.ext] as [String: Any]
            meta["path_length_m"] = pathLength
            meta["coverage"] = coverageFrac
            meta["finished"] = true
            if !saveWarnings.isEmpty { meta["save_warnings"] = saveWarnings }
        }
        CaptureStore.shared.decorate(&meta, folder: folder)
        if let d = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
            try? d.write(to: folder.appendingPathComponent("capture.json"), options: .atomic)
        }
    }

    // MARK: project frame / torch

    private func updateReloc(track: Track, ok: Bool, t: Double) {
        if case .limited(let r) = track, r == "relocalizing" { sawRelocalizing = true }
        if ok {
            if normalSince == nil { normalSince = t }
        } else {
            normalSince = nil
        }
        // aligned = normal tracking after ARKit reported relocalizing (or 1 s of normal tracking)
        if ok, sawRelocalizing || (normalSince.map { t - $0 > 1.0 } ?? false) {
            relocAligned = true
            log?.write("relocalized against the project anchor")
            DispatchQueue.main.async { if self.reloc == .relocalizing { self.reloc = .aligned } }
        }
    }

    /// On the recorder queue. ARKit owns the device; torch changes are best effort and logged.
    private func setTorch(_ on: Bool) {
        guard let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera, dev.hasTorch else {
            if torchError == nil { torchError = "no torch on the ARKit camera"; log?.write("torch: \(torchError!)") }
            return
        }
        do {
            try dev.lockForConfiguration()
            if on { try dev.setTorchModeOn(level: AVCaptureDevice.maxAvailableTorchLevel) } else { dev.torchMode = .off }
            dev.unlockForConfiguration()
        } catch {
            if torchError == nil { torchError = error.localizedDescription; log?.write("torch failed: \(error.localizedDescription)") }
        }
    }

    /// Material mode summary for material.json (recorder queue).
    var torchReport: [String: Any] {
        ["level": Double(AVCaptureDevice.maxAvailableTorchLevel), "period_frames": torchPeriod, "enabled": materialTorch,
         "ok": materialTorch && torchEverActive && torchError == nil, "error": torchError ?? (materialTorch ? NSNull() : "torch disabled" as Any)]
    }

    // MARK: helpers

    static func flat(_ m: simd_float4x4) -> [Float] {
        [m.columns.0.x, m.columns.0.y, m.columns.0.z, m.columns.0.w,
         m.columns.1.x, m.columns.1.y, m.columns.1.z, m.columns.1.w,
         m.columns.2.x, m.columns.2.y, m.columns.2.z, m.columns.2.w,
         m.columns.3.x, m.columns.3.y, m.columns.3.z, m.columns.3.w]
    }

    static func intrinsics(_ k: simd_float3x3) -> [Double] {
        [Double(k.columns.0.x), Double(k.columns.1.y), Double(k.columns.2.x), Double(k.columns.2.y)]
    }

    static func deviceId() -> String {
        var s = utsname()
        uname(&s)
        return withUnsafeBytes(of: &s.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        q.async { self.log?.write("session failed: \(error.localizedDescription)") }
        Diagnostics.log("AR session failed: \(error.localizedDescription) (profile \(profile.rawValue))")
        publish { $0.message = "AR session failed: \(error.localizedDescription)" }
    }

    func sessionWasInterrupted(_ session: ARSession) {
        q.async { self.log?.write("session interrupted") }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        q.async { self.log?.write("session interruption ended") }
    }
}

enum AppInfo {
    static var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(v) (\(b))"
    }
}
