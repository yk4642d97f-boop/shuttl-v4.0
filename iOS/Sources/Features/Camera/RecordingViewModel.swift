import Foundation
import SwiftData
import Combine
import AVFoundation
import CoreImage
import CoreMotion
import SwiftUI
import ShuttlCore
import ShuttlPresent
import ShuttlRuntime

@MainActor
@Observable
final class RecordingViewModel {
    private(set) var isRecording = false

    /// Feedback after pressing stop.
    enum SaveNotice: Equatable {
        case finishing                  // AVFoundation is still writing the file
        case saved                      // file complete, match created, upload started
        case failed(String)
    }
    private(set) var saveNotice: SaveNotice?

    let cameraSession = CameraSession()
    /// Injected by the view from the environment (app-lifetime, outlives this screen).
    var matchPipeline: MatchPipeline?
    /// Court type chosen on screen; captured when a take starts.
    var courtType: CourtType = .singles
    /// Front camera in use: the preview is mirrored, so the overlay must be too.
    private(set) var isFrontCamera = false
    private(set) var isSwitchingCamera = false
    /// Hardware has both lenses (false in the simulator).
    let hasBothCameras = CameraSession.canSwitchCameras
    private var isOnScreen = false

    /// The flip button is only live when idle.
    var canSwitchCamera: Bool {
        #if DEBUG
        if DemoMode.isOn { return !isRecording }
        #endif
        return hasBothCameras && !isRecording && !isSwitchingCamera
    }

    /// Live Pre-Flight Alignment guide: court lines found in preview frames (never gates recording).
    private(set) var courtLock: CourtLockDisplay = .searching
    /// Quiet manual-lock trigger shown if automatic pre-lock hasn't locked after 8 s.
    private(set) var canOfferManualPreLock = false
    private let courtLockEngine = CourtLockEngine()
    private var courtLockTask: Task<Void, Never>?
    private var manualPreLockTimerTask: Task<Void, Never>?
    private var cancellables = Set<AnyCancellable>()
    private let motionSentinel = TripodMotionSentinel()

    // MARK: - Camera power
    // The camera runs only while this screen is visible, the app is active, and awake.
    // It sleeps after `idleTimeout` without a take so preview & calibration never waste battery.

    /// Why the camera is asleep; nil while awake (or the screen isn't showing).
    enum Sleep: Equatable {
        /// No take for `idleTimeout`.
        case idle
    }
    private(set) var sleep: Sleep?
    /// The last preview frame, shown desaturated behind the sleep card (nil until one arrived).
    private(set) var sleepStill: CGImage?

    static let idleTimeout: Duration = .seconds(90)
    static let manualPreLockDelay: Duration = .seconds(8)
    private var isSceneActive = true
    private var idleTask: Task<Void, Never>?
    private var cameraRunning = false
    private let lastFrame = LastFrameBox()
    private let frameSize = FrameSizeBox()

    /// The screen appeared (or came back from another tab).
    func onAppear() async {
        isOnScreen = true
        #if DEBUG
        if DemoMode.showsSaveNotice { saveNotice = .saved }
        if let lock = DemoMode.courtLock { courtLock = lock; courtLockTask = Task {} }
        if DemoMode.fakesRecording { isRecording = true; return }
        if let sleep = DemoMode.cameraSleep { self.sleep = sleep; return }
        #endif
        refreshStorage()
        await cameraSession.requestPermissionAndConfigure()
        wake()
    }

    func onDisappear() {
        isOnScreen = false
        if isRecording { stopRecording() }
        stopCamera()
        sleep = nil
    }

    /// scenePhase: background / inactive stops the camera; coming back resumes it (or keeps it asleep).
    func sceneBecame(active: Bool) {
        guard active != isSceneActive else { return }
        isSceneActive = active
        guard isOnScreen else { return }
        if !active {
            if !isRecording { stopCamera() }
        } else if sleep == nil {
            wake()
        }
    }

    /// Tap on the sleep card, or the phone raised to landscape: the camera comes back now.
    func wake() {
        #if DEBUG
        if DemoMode.cameraSleep != nil { sleep = nil; return }
        #endif
        sleep = nil
        guard isOnScreen, isSceneActive else { return }
        startCamera()
        armIdleTimer()
    }

    /// Any touch on the live screen restarts the idle clock.
    func noteActivity() {
        guard sleep == nil, !isRecording else { return }
        armIdleTimer()
    }

    private func goToSleep(_ reason: Sleep) {
        guard !isRecording else { return }
        idleTask?.cancel()
        idleTask = nil
        if let still = lastFrame.take() { sleepStill = still }
        stopCamera()
        withAnimation(AppAnimation.spring) { sleep = reason }
    }

    private func armIdleTimer() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            try? await Task.sleep(for: Self.idleTimeout)
            guard !Task.isCancelled, let self, !self.isRecording, self.sleep == nil else { return }
            self.goToSleep(.idle)
        }
    }

    private func startCamera() {
        guard !cameraRunning else { return }
        cameraRunning = true
        // Auto-lock mid-match would background the app and cut the recording.
        IdleTimerGuard.acquire("camera")
        cameraSession.startRunning()
        startCourtLock()
    }

    private func stopCamera() {
        idleTask?.cancel()
        idleTask = nil
        guard cameraRunning else { return }
        cameraRunning = false
        IdleTimerGuard.release("camera")
        cameraSession.stopRunning()
        cancellables.removeAll()
        stopCourtLock()
    }

    /// Keeps a downscaled copy of every 30th preview frame (capture queue), for the sleep card and manual pre-lock.
    final class LastFrameBox: @unchecked Sendable {
        private let lock = NSLock()
        private var buffer: CVPixelBuffer?
        private var frames = 0
        func update(from sample: CMSampleBuffer) {
            let due = lock.withLock { () -> Bool in frames += 1; return frames % 30 == 1 }
            guard due, let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
            lock.withLock { buffer = pixels }
        }
        /// A desaturated still of the newest kept frame (main actor, once, when going to sleep).
        func take() -> CGImage? {
            guard let pixels = lock.withLock({ buffer }) else { return nil }
            lock.withLock { buffer = nil }
            let image = CIImage(cvPixelBuffer: pixels)
                .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0.15, kCIInputContrastKey: 0.85])
            return CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent)
        }
        /// Full-colour still of the newest kept frame for manual 4-corner Pre-Flight calibration.
        func takeRaw() -> CGImage? {
            guard let pixels = lock.withLock({ buffer }) else { return nil }
            let image = CIImage(cvPixelBuffer: pixels)
            return CIContext(options: [.cacheIntermediates: false]).createCGImage(image, from: image.extent)
        }
    }

    /// Upright pixel buffer dimensions from the capture queue.
    final class FrameSizeBox: @unchecked Sendable {
        private let lock = NSLock()
        private var size = ImageSize(width: 1920, height: 1080)
        var current: ImageSize { lock.withLock { size } }
        func update(width: Int, height: Int) {
            guard width > 0, height > 0 else { return }
            lock.withLock { size = ImageSize(width: width, height: height) }
        }
    }

    /// Watches tripod orientation & rotation rate at 10 Hz while recording to flag bumped frames for the cloud.
    @MainActor
    final class TripodMotionSentinel {
        private let motion = CMMotionManager()
        private var startTime: Date?
        private var baselineGravity: CMAcceleration?
        private var lastBumpTime: Double = -10
        private var movedTimestamps: [Double] = []

        func start() {
            stop()
            startTime = Date()
            baselineGravity = nil
            lastBumpTime = -10
            movedTimestamps = []
            guard motion.isDeviceMotionAvailable else { return }
            motion.deviceMotionUpdateInterval = 0.1
            motion.startDeviceMotionUpdates(to: .main) { [weak self] data, _ in
                guard let data else { return }
                MainActor.assumeIsolated { self?.sample(data) }
            }
        }

        @discardableResult
        func stop() -> [Double] {
            if motion.isDeviceMotionActive { motion.stopDeviceMotionUpdates() }
            let out = movedTimestamps
            movedTimestamps = []
            startTime = nil
            baselineGravity = nil
            return out
        }

        private func sample(_ data: CMDeviceMotion) {
            guard let startTime else { return }
            let elapsed = Date().timeIntervalSince(startTime)
            guard elapsed >= 0.5 else {
                baselineGravity = data.gravity
                return
            }
            let rot = data.rotationRate
            let rotMag = sqrt(rot.x * rot.x + rot.y * rot.y + rot.z * rot.z)
            var tiltDeg = 0.0
            if let base = baselineGravity {
                let g = data.gravity
                let dot = min(1.0, max(-1.0, g.x * base.x + g.y * base.y + g.z * base.z))
                tiltDeg = acos(dot) * 180.0 / .pi
            } else {
                baselineGravity = data.gravity
            }
            if (rotMag > 0.25 || tiltDeg > 1.5), elapsed - lastBumpTime >= 2.0 {
                lastBumpTime = elapsed
                movedTimestamps.append((elapsed * 10).rounded() / 10)
                baselineGravity = data.gravity
            }
        }
    }

    func toggleRecording() {
        if isRecording { stopRecording() } else { startRecording() }
    }

    func dismissNotice() { saveNotice = nil }

    /// Front ⇄ back. The session is reconfigured on its queue; afterwards Pre-Flight lock starts fresh.
    func toggleCamera() {
        guard canSwitchCamera else { return }
        #if DEBUG
        if DemoMode.isOn { isFrontCamera.toggle(); return }
        #endif
        isSwitchingCamera = true
        cameraSession.switchCamera { [weak self] position in
            guard let self else { return }
            self.isFrontCamera = position == .front
            self.isSwitchingCamera = false
            self.restartCourtLock()
        }
    }

    /// Snapshot for manual 4-corner Pre-Flight lock when automatic court detection fails in tough gyms.
    func prepareManualPreLock() -> CalibrationFrame? {
        guard let image = lastFrame.takeRaw() else { return nil }
        return CalibrationFrame(image: image, initial: nil)
    }

    /// Applies user-tapped corners directly into `CourtLockEngine` before recording starts.
    func applyManualPreLock(_ corners: [String: CGPoint]) {
        let normalized = CourtCorners.manualCorners(corners)
        let size = frameSize.current
        courtLockEngine.lockManually(normalizedCorners: normalized, imageSize: size)
        updateManualPreLockTimer(for: courtLock.phase)
    }

    var durationText: String {
        let d = cameraSession.recordingDuration
        let minutes = Int(d) / 60
        let seconds = Int(d) % 60
        let tenths = Int((d - Double(Int(d))) * 10)
        return String(format: "%02d:%02d.%d", minutes, seconds, tenths)
    }

    /// - Parameter mirrored: the preview is mirrored (front camera) while captured frames are not,
    ///   so x is flipped in normalised space before mapping.
    nonisolated static func aspectFill(
        _ points: [CGPoint], imageSize: CGSize, into view: CGSize, mirrored: Bool = false
    ) -> [CGPoint] {
        let points = mirrored ? points.map { CGPoint(x: 1 - $0.x, y: $0.y) } : points
        guard imageSize.width > 0, imageSize.height > 0 else {
            return points.map { CGPoint(x: $0.x * view.width, y: $0.y * view.height) }
        }
        let s = max(view.width / imageSize.width, view.height / imageSize.height)
        let ox = (view.width - imageSize.width * s) / 2, oy = (view.height - imageSize.height * s) / 2
        return points.map { CGPoint(x: $0.x * imageSize.width * s + ox, y: $0.y * imageSize.height * s + oy) }
    }

    // MARK: - Pre-Flight court lock

    private func startCourtLock() {
        guard courtLockTask == nil else { return }
        cameraSession.framePublisher
            .sink(receiveValue: Self.courtLockSink(courtLockEngine, focal: focal, frameSize: frameSize, last: lastFrame))
            .store(in: &cancellables)
        let engine = courtLockEngine
        updateManualPreLockTimer(for: courtLock.phase)
        courtLockTask = Task { [weak self] in
            for await state in engine.states() {
                guard let self else { return }
                let display = CourtLockDisplay(state, mirrored: self.isFrontCamera)
                if display != self.courtLock {
                    self.courtLock = display
                    self.updateManualPreLockTimer(for: display.phase)
                }
            }
        }
    }

    private func stopCourtLock() {
        manualPreLockTimerTask?.cancel()
        manualPreLockTimerTask = nil
        canOfferManualPreLock = false
        courtLockTask?.cancel()
        courtLockTask = nil
        courtLockEngine.reset()
        courtLock = .searching
    }

    private func restartCourtLock() {
        cancellables.removeAll()
        stopCourtLock()
        guard isOnScreen, cameraRunning else { return }
        startCourtLock()
    }

    private func updateManualPreLockTimer(for phase: CourtLockDisplay.Phase) {
        switch phase {
        case .searching, .lost:
            guard !isRecording, sleep == nil, !canOfferManualPreLock, manualPreLockTimerTask == nil else { return }
            manualPreLockTimerTask = Task { [weak self] in
                try? await Task.sleep(for: Self.manualPreLockDelay)
                guard !Task.isCancelled, let self, !self.isRecording, self.sleep == nil else { return }
                if self.courtLock.phase == .searching || self.courtLock.phase == .lost {
                    self.canOfferManualPreLock = true
                }
            }
        case .candidate, .warning, .locked:
            manualPreLockTimerTask?.cancel()
            manualPreLockTimerTask = nil
            canOfferManualPreLock = false
        }
    }

    /// Runs on the capture queue; the engine samples at 2 Hz and works on its own queues.
    private nonisolated static func courtLockSink(
        _ engine: CourtLockEngine,
        focal: FocalBox,
        frameSize: FrameSizeBox,
        last: LastFrameBox
    ) -> @Sendable (CMSampleBuffer) -> Void {
        { sample in
            focal.update(from: sample)
            last.update(from: sample)
            guard let buffer = CMSampleBufferGetImageBuffer(sample) else { return }
            let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
            frameSize.update(width: w, height: h)
            let longSide = Double(max(w, h))
            let bufferFocal = focal.current.map { $0 * longSide / 1920.0 }
            engine.ingest(pixelBuffer: buffer, time: CMSampleBufferGetPresentationTimeStamp(sample), focalPx: bufferFocal)
        }
    }

    /// The latest lens focal length (px at 1080p width) from the capture intrinsics.
    final class FocalBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Double?
        private var frames = 0
        var current: Double? { lock.withLock { value } }
        /// Every 30th frame: the value only changes when the lens refocuses.
        func update(from sample: CMSampleBuffer) {
            let due = lock.withLock { () -> Bool in frames += 1; return frames % 30 == 1 }
            guard due, let f = MatchInputs.focalPx(from: sample, videoLongSide: 1920) else { return }
            lock.withLock { value = f }
        }
    }
    private let focal = FocalBox()

    // MARK: - Recording

    private func startRecording() {
        refreshStorage()
        if let storage, !storage.canStartRecording {
            saveNotice = .failed(storage.message ?? "手机空间不够了，先清理一些照片或视频再录")
            return
        }
        let url = VideoStore.newRecordingURL()
        let court = courtType
        let size = frameSize.current
        let longSide = Double(max(size.width, size.height))
        let focalPx = focal.current.map { $0 * longSide / 1920.0 }
        let hint = courtLockEngine.lockedCameraHint(recordingSize: size)
        motionSentinel.start()
        // Strong pipeline capture: the take is ingested even if this screen is gone by then.
        let matchPipeline = matchPipeline
        let started = cameraSession.startRecording(to: url) { [weak self] take in
            let movedAt = self?.motionSentinel.stop() ?? []
            let notice = Self.ingest(take, fileURL: url, court: court, cameraHint: hint,
                                     focalHintPx: focalPx, cameraMovedAtSeconds: movedAt,
                                     pipeline: matchPipeline)
            guard let self else { return }
            // The take can end on its own (disk full, interruption): don't leave a live stop button.
            if self.isRecording {
                self.isRecording = false
                self.courtLockEngine.resume()
            }
            self.saveNotice = notice
        }
        guard started else {
            motionSentinel.stop()
            saveNotice = .failed("相机还没准备好，请稍后再试")
            return
        }
        saveNotice = nil
        isRecording = true
        manualPreLockTimerTask?.cancel()
        manualPreLockTimerTask = nil
        canOfferManualPreLock = false
        idleTask?.cancel()
        idleTask = nil
        // Calibration searches would compete with 1080p60 encoding; the locked cameraHint already rides to cloud.
        courtLockEngine.pause()
        watchStorageWhileRecording()
    }

    /// Free space on the phone; nil until first checked (or when it can't be read).
    private(set) var storage: StorageStatus?

    /// A line for the record screen when space is short (nil when there's plenty).
    var storageMessage: String? { storage?.message }

    /// The storage line with how loud it should be (refusing to record or stopping is serious).
    var storageChip: SystemChipItem? {
        storage.flatMap(SystemChipItem.init(storage:))
    }

    func refreshStorage() { storage = StorageGuard().check() }

    /// Every 10 s while recording: stop and save before the disk fills up.
    private func watchStorageWhileRecording() {
        Task { [weak self] in
            while let self, self.isRecording {
                self.refreshStorage()
                if self.storage?.mustStopRecording == true { self.stopRecording(); return }
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func stopRecording() {
        isRecording = false
        armIdleTimer()
        courtLockEngine.resume()
        #if DEBUG
        if DemoMode.fakesRecording {
            motionSentinel.stop()
            saveNotice = .saved
            return
        }
        #endif
        saveNotice = .finishing
        cameraSession.stopRecording()
        // Safety net: AVFoundation normally finalises within a second or two.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard let self, self.saveNotice == .finishing else { return }
            self.saveNotice = .failed("保存录像超时，请到「比赛」查看是否已生成")
        }
    }

    /// Hands a finished file to the pipeline; returns what to tell the user.
    private static func ingest(
        _ take: CameraSession.FinishedTake, fileURL: URL, court: CourtType,
        cameraHint: CameraModel?, focalHintPx: Double?, cameraMovedAtSeconds: [Double],
        pipeline: MatchPipeline?
    ) -> SaveNotice {
        if let message = take.errorMessage { return .failed(message) }
        guard let pipeline else { return .failed("录像已保存在本机，但上传服务未就绪") }
        do {
            try pipeline.ingestRecording(fileURL: fileURL, durationSeconds: take.durationSeconds, courtType: court,
                                         cameraHint: cameraHint, focalHintPx: focalHintPx,
                                         cameraMovedAtSeconds: cameraMovedAtSeconds)
            return .saved
        } catch {
            return .failed(MatchPipeline.failureReason(for: error))
        }
    }
}
