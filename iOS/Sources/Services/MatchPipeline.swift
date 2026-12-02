import AVFoundation
import Foundation
import Network
import ShuttlCore
import ShuttlPresent
import ShuttlRuntime
import SwiftData
import UIKit

extension Notification.Name {
    /// Posted when a pipeline call was rejected as unauthenticated (refresh failed too).
    static let shuttlSessionExpired = Notification.Name("ShuttlSessionExpired")
}

enum PipelineError: Error, Equatable, Sendable {
    case videoMissing
    case invalidRecording
    case analysisFailed(String?)
    /// The analysis ran but found nothing usable; the payload is already the user sentence.
    case analysisUnusable(String)
    case analysisStalled
    case matchDeleted
    case originalAccountRequired
    case pendingRemoteCommand
}

/// Live (non-persisted) progress of a running pipeline task.
struct PipelineActivity: Equatable, Sendable {
    enum Phase: Equatable, Sendable { case creating, uploading, analyzing, fetching }

    var phase: Phase
    /// 0–1 while uploading, nil until the first progress callback.
    var uploadFraction: Double?
    /// Celery-reported percent while analysing.
    var analysisPercent: Int?
    /// The job is queued (PENDING) and no worker has picked it up yet.
    var isQueued = false
}

/// App-lifetime coordinator: finished recording → cloud upload → cloud analysis → results in SwiftData.
///
/// Everything touching SwiftData runs on the main actor against the container's
/// main context (the same one the views' @Query reads). Network calls go through
/// a Sendable `MatchBackend`. Progress is persisted in `Match.status` +
/// `Match.pipelineStep`, so a killed app resumes from the right step and a failed
/// match retries from where it stopped.
@MainActor
@Observable
final class MatchPipeline {
    /// Durable operations awaiting a server acknowledgement.
    private(set) var pendingRemoteCount = 0
    private(set) var remoteSyncMessage: String?
    @ObservationIgnored private let remoteCommands: RemoteCommandQueue
    @ObservationIgnored private var networkMonitor: NWPathMonitor?
    @ObservationIgnored private var discarding: Set<PersistentIdentifier> = []
    /// Progress for matches with a running task, keyed by model id.
    private(set) var activities: [PersistentIdentifier: PipelineActivity] = [:]

    @ObservationIgnored let context: ModelContext
    @ObservationIgnored private let backend: any MatchBackend
    @ObservationIgnored private let poller: JobPollingService
    @ObservationIgnored private let resumesAutomatically: Bool
    @ObservationIgnored private var running: [PersistentIdentifier: Running] = [:]

    private struct Running {
        let token: UUID
        let task: Task<Void, Never>
    }

    init(
        context: ModelContext,
        backend: any MatchBackend,
        pollOptions: JobPollingService.Options = .standard,
        resumesAutomatically: Bool = true,
        remoteCommands: RemoteCommandQueue = .shared
    ) {
        self.remoteCommands = remoteCommands
        self.context = context
        self.backend = backend
        self.poller = JobPollingService(backend: backend, options: pollOptions)
        self.resumesAutomatically = resumesAutomatically
    }

    /// The app's pipeline. Demo mode (and unit-test hosting) never touches the network.
    static func live(container: ModelContainer) -> MatchPipeline {
        #if DEBUG
        if DemoMode.isOn {
            return MatchPipeline(context: container.mainContext, backend: OfflineMatchBackend(),
                                 resumesAutomatically: false)
        }
        #endif
        let underTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
        let pipeline = MatchPipeline(context: container.mainContext, backend: LiveMatchBackend(),
                                     resumesAutomatically: !underTests)
        if !underTests {
            pipeline.startRemoteSyncMonitoring()
            #if os(iOS)
            metricKit.start()
            #endif
        }
        return pipeline
    }

    #if os(iOS)
    /// Crash / hang / memory reports from iOS, kept under Documents/Diagnostics/MetricKit.
    private static let metricKit = MetricKitSink()
    #endif

    // MARK: - Public API

    func activity(for match: Match) -> PipelineActivity? { activities[match.persistentModelID] }

    func isRunning(_ match: Match) -> Bool { running[match.persistentModelID] != nil }

    /// Called once the movie file is completely written. Inserts the match and starts uploading.
    /// - Parameters:
    ///   - cameraHint: the court locked during Pre-Flight Alignment; prioritized by cloud `refine_camera`.
    ///   - focalHintPx: focal length in px at the recording resolution.
    ///   - cameraMovedAtSeconds: elapsed timestamps where tripod motion exceeded threshold while recording.
    @discardableResult
    func ingestRecording(fileURL: URL, durationSeconds: Double, courtType: CourtType,
                         cameraHint: CameraModel? = nil, focalHintPx: Double? = nil,
                         cameraMovedAtSeconds: [Double]? = nil) throws -> Match {
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? Int) ?? 0
        guard size > 0 else { throw PipelineError.invalidRecording }
        let match = Match(
            durationSeconds: durationSeconds.isFinite ? max(0, durationSeconds) : 0,
            status: .uploading,
            localVideoPath: VideoStore.storedPath(for: fileURL),
            courtType: courtType,
            pipelineStep: .create
        )
        let moved = cameraMovedAtSeconds.flatMap { $0.isEmpty ? nil : $0 }
        if cameraHint != nil || focalHintPx != nil || moved != nil {
            try? MatchInputs(cameraHint: cameraHint, focalHintPx: focalHintPx,
                             cameraMovedAtSeconds: moved).save(matchID: match.id)
        }
        context.insert(match)
        persist()
        start(match)
        return match
    }

    /// Runs (or resumes) the pipeline for a match. No-op if it is already running or done.
    func start(_ match: Match) {
        guard match.status != .done, !discarding.contains(match.persistentModelID) else { return }
        if match.pipelineStep == nil { match.pipelineStep = inferredStep(for: match) }
        persist()  // a permanent persistentModelID before we key anything on it
        let id = match.persistentModelID
        guard running[id] == nil else { return }
        let token = UUID()
        let task = Task { [weak self] () -> Void in
            guard let self else { return }
            await self.run(id, token: token)
        }
        running[id] = Running(token: token, task: task)
    }

    /// "重试": resumes a failed match from the step it stopped at.
    func retry(_ match: Match) {
        guard match.status == .failed, running[match.persistentModelID] == nil else { return }
        let step = match.pipelineStep ?? inferredStep(for: match)
        match.pipelineStep = step
        match.failureReason = nil
        match.failureRetryable = nil
        match.status = step >= .analyze ? .analyzing : .uploading
        start(match)
    }

    /// Stops work for a match (e.g. before it is deleted).
    func cancel(_ match: Match) {
        let id = match.persistentModelID
        running[id]?.task.cancel()
        running[id] = nil
        activities[id] = nil
    }

    /// Signing out detaches the cloud pipeline; pending steps can resume after sign-in.
    func suspendCloudWork() {
        for run in running.values { run.task.cancel() }
        running = [:]
        activities = [:]
    }

    /// Save the remote intent before deleting any local files or rows.
    func discard(_ match: Match) async throws {
        let id = match.persistentModelID
        guard !discarding.contains(id) else { throw PipelineError.pendingRemoteCommand }
        discarding.insert(id)
        defer { discarding.remove(id) }
        cancel(match)
        if hasCloudCopy(match) {
            let account: RemoteAccount
            if let stored = match.cloudAccount { account = stored }
            else {
                // Legacy rows need a successful authenticated ownership lookup first.
                _ = try await scopedBackend(for: match, allowNew: false)
                guard let verified = match.cloudAccount else { throw PipelineError.originalAccountRequired }
                account = verified
            }
            try await remoteCommands.enqueue(account: account, matchID: match.id, kind: .delete)
            // Upload cancellation is idempotent. A failed receipt cleanup must keep the row visible.
            try await backend.scoped(to: account).forgetUpload(matchID: match.id)
        }
        AnalysisStore.delete(match.analysisPath)
        AnalysisStore.archive().deleteAll(matchID: match.id, video: match.localVideoURL)
        MatchInputs.delete(matchID: match.id)
        Task { await syncRemoteCommands() }
    }

    func hasCloudCopy(_ match: Match) -> Bool {
        guard backend.usesRemoteStorage else { return false }
        if match.cloudAccount != nil || match.cloudJobID != nil { return true }
        if match.pipelineStep == .create && match.cloudCreateRequested == false { return false }
        return true
    }

    func canCancelRemotely(_ match: Match) -> Bool {
        match.status == .analyzing && match.pipelineStep == .poll && match.cloudJobID != nil && hasCloudCopy(match)
    }

    func cancelRemotely(_ match: Match) async throws {
        guard canCancelRemotely(match), let jobID = match.cloudJobID else { return }
        _ = try await scopedBackend(for: match, allowNew: false)
        guard let account = match.cloudAccount else { throw PipelineError.originalAccountRequired }
        try await remoteCommands.enqueue(account: account, matchID: match.id, kind: .cancel, jobID: jobID)
        cancel(match)
        match.status = .failed
        match.failureReason = "已请求取消云端分析；联网后同步，可稍后重试"
        match.failureRetryable = true
        match.pipelineStep = .analyze
        try context.save()
        await syncRemoteCommands()
    }

    func syncRemoteCommands() async {
        await remoteCommands.flush(using: backend)
        pendingRemoteCount = await remoteCommands.count()
        remoteSyncMessage = await remoteCommands.storageErrorMessage()
        if pendingRemoteCount > 0 && remoteSyncMessage == nil {
            remoteSyncMessage = "还有 \(pendingRemoteCount) 项云端删除或取消待同步，请联网并登录原账号"
        }
    }

    private func startRemoteSyncMonitoring() {
        guard networkMonitor == nil else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor [weak self] in await self?.syncRemoteCommands() }
        }
        monitor.start(queue: DispatchQueue(label: "com.shuttl.remote-actions"))
        networkMonitor = monitor
    }

    /// Bind new uploads before their first RPC; verify legacy rows instead of silently moving them.
    private func scopedBackend(for match: Match, allowNew: Bool) async throws -> any MatchBackend {
        guard let account = await backend.remoteAccount() else { throw PipelineError.originalAccountRequired }
        try Task.checkCancellation()
        if let original = match.cloudAccount {
            guard original == account else { throw PipelineError.originalAccountRequired }
        } else {
            if !allowNew {
                do { _ = try await backend.scoped(to: account).getMatch(id: match.id) }
                catch APIError.serverError(404, _) { throw PipelineError.originalAccountRequired }
                try Task.checkCancellation()
                guard await backend.remoteAccount() == account else { throw PipelineError.originalAccountRequired }
            }
            match.cloudAccount = account
        }
        if allowNew { match.cloudCreateRequested = true }
        // A previous save may have failed while the values remain in memory: retry it before any RPC.
        try context.save()
        return backend.scoped(to: account)
    }

    private func requireNoPendingCommand(_ match: Match) async throws {
        guard let account = match.cloudAccount else { return }
        await remoteCommands.flush(using: backend)
        let pending = try await remoteCommands.pending(account: account, matchID: match.id)
        guard pending.isEmpty else { throw PipelineError.pendingRemoteCommand }
        try Task.checkCancellation()
    }

    // MARK: - User fixes

    /// The user's call for one rally (from the rally list): who won it, or "not a rally";
    /// nil restores the AI's call. The rows, the score and the saved result follow.
    func correctRally(_ match: Match, startFrame: Int, fix: ScoreCorrections.Fix?) async throws {
        guard let stored = match.analysisPath, let url = VideoStore.resolve(stored) else { return }
        let corrected = try await Task.detached(priority: .userInitiated) { () -> MatchAnalysis? in
            guard let original = try? AnalysisArchive.load(analysisAt: url) else { return nil }
            var corrections = ScoreCorrections.load(forAnalysisAt: url)
            corrections.fixes[startFrame] = fix
            try corrections.save(forAnalysisAt: url)
            return corrections.applied(to: original)
        }.value
        guard let corrected else { return }
        MatchAnalysisMapper.apply(corrected, to: match)
        persist()
    }

    /// Drops every fix the user made to this match's rallies.
    func clearCorrections(_ match: Match) async {
        guard let stored = match.analysisPath, let url = VideoStore.resolve(stored) else { return }
        let original = await Task.detached(priority: .userInitiated) { () -> MatchAnalysis? in
            try? FileManager.default.removeItem(at: ScoreCorrections.url(forAnalysisAt: url))
            return try? AnalysisArchive.load(analysisAt: url)
        }.value
        guard let original else { return }
        MatchAnalysisMapper.apply(original, to: match)
        persist()
    }

    /// Analyses the match again with court corners the user placed
    /// (normalised 0…1 of the upright frame, CourtModel names such as "nb_ld").
    /// The previous result stays on screen until the new one is saved; old fixes are dropped
    /// because the rallies may come out differently.
    func reanalyze(_ match: Match, corners: [String: CGPoint]) {
        cancel(match)
        var inputs = MatchInputs.load(matchID: match.id)
        inputs.manualCorners = CourtCorners.manualCorners(corners)
        inputs.cloudReanalysisID = UUID()
        try? inputs.save(matchID: match.id)
        if let stored = match.analysisPath, let url = VideoStore.resolve(stored) {
            try? FileManager.default.removeItem(at: ScoreCorrections.url(forAnalysisAt: url))
        }
        match.status = .analyzing
        match.pipelineStep = match.cloudAccount == nil ? .create : .analyze
        match.failureReason = nil
        persist()
        start(match)
    }

    /// An upright still from the match video for the corner-tap screen (about a quarter in,
    /// when players are usually in position), plus its size in pixels.
    nonisolated static func calibrationFrame(for videoURL: URL) async -> (CGImage, CGSize)? {
        let asset = AVURLAsset(url: videoURL)
        guard let duration = try? await asset.load(.duration), duration.seconds.isFinite else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
        let at = CMTime(seconds: max(0, duration.seconds * 0.25), preferredTimescale: 600)
        guard let (image, _) = try? await generator.image(at: at) else { return nil }
        return (image, CGSize(width: image.width, height: image.height))
    }

    /// Picks up matches left uploading/analysing (app killed, suspended mid-upload, re-login).
    func resumePending() {
        guard resumesAutomatically else { return }
        Task { await syncRemoteCommands() }
        let matches = (try? context.fetch(FetchDescriptor<Match>())) ?? []
        for match in matches where match.status == .uploading || match.status == .analyzing {
            start(match)
        }
    }

    /// Test helper: waits until no pipeline task is running.
    func waitUntilIdle() async {
        while let next = running.values.first {
            await next.task.value
        }
    }

    // MARK: - Run loop

    private enum StepResult {
        case next(PipelineStep)
        case finished
    }

    private enum Heal: Hashable {
        case recreate   // server no longer knows the match
        case reupload   // server has the match but not the video
    }

    private func run(_ id: PersistentIdentifier, token: UUID) async {
        defer {
            if running[id]?.token == token {
                running[id] = nil
                activities[id] = nil
            }
        }
        var healed: Set<Heal> = []
        // Four steps plus the odd server-directed detour; bounded so nothing can spin.
        for _ in 0..<12 {
            guard !Task.isCancelled, let match = fetch(id) else { return }
            let step = match.pipelineStep ?? inferredStep(for: match)
            do {
                switch try await perform(step, id) {
                case .finished:
                    return
                case .next(let nextStep):
                    try current(id).pipelineStep = nextStep
                    persist()
                }
            } catch is CancellationError {
                return
            } catch PipelineError.matchDeleted {
                return
            } catch {
                if Task.isCancelled { return }
                if let heal = Self.heal(for: error, at: step), !healed.contains(heal), let match = fetch(id) {
                    healed.insert(heal)
                    if heal == .reupload {
                        do { try await backend.forgetUpload(matchID: match.id) }
                        catch { fail(id, at: step, error: error); return }
                    }
                    match.pipelineStep = heal == .recreate ? .create : .upload
                    persist()
                    continue
                }
                fail(id, at: step, error: error)
                return
            }
        }
    }

    private func perform(_ step: PipelineStep, _ id: PersistentIdentifier) async throws -> StepResult {
        let match = try current(id)
        _ = try await scopedBackend(for: match, allowNew: step == .create)
        try await requireNoPendingCommand(match)
        switch step {
        case .create:  try await createRemote(id); return .next(.upload)
        case .upload:  try await upload(id); return .next(.analyze)
        case .analyze: try await analyze(id); return .next(.poll)
        case .poll:    return try await poll(id)
        }
    }

    // MARK: Steps

    private func createRemote(_ id: PersistentIdentifier) async throws {
        let match = try current(id)
        guard let url = match.localVideoURL, FileManager.default.fileExists(atPath: url.path) else {
            throw PipelineError.videoMissing
        }
        match.status = .uploading
        persist()
        activities[id] = PipelineActivity(phase: .creating)
        let service = try await scopedBackend(for: match, allowNew: true)
        let remote = try await service.createMatch(id: match.id, durationSeconds: match.durationSeconds)

        let updated = try current(id)
        guard remote.id == updated.id else { throw APIError.serverError(409, "服务器未保留比赛编号，请更新服务器") }
        updated.cloudJobID = nil
        persist()
    }

    private func upload(_ id: PersistentIdentifier) async throws {
        let match = try current(id)
        guard let fileURL = match.localVideoURL, FileManager.default.fileExists(atPath: fileURL.path) else {
            throw PipelineError.videoMissing
        }
        let matchID = match.id
        match.status = .uploading
        persist()
        activities[id] = PipelineActivity(phase: .uploading)

        let progress: @Sendable (Double) -> Void = { [weak self] fraction in
            Task { @MainActor in self?.reportUpload(fraction, id) }
        }
        let service = try await scopedBackend(for: match, allowNew: false)
        try await service.uploadVideo(matchID: matchID, fileURL: fileURL, progress: progress)
    }

    private func analyze(_ id: PersistentIdentifier) async throws {
        let match = try current(id)
        let matchID = match.id
        let doubles = match.courtType == .doubles
        match.status = .analyzing
        persist()
        activities[id] = PipelineActivity(phase: .analyzing, isQueued: true)

        let service = try await scopedBackend(for: match, allowNew: false)
        let job = try await service.triggerAnalysis(matchID: matchID, doubles: doubles, inputs: MatchInputs.load(matchID: matchID))
        let updated = try current(id)
        updated.cloudJobID = job.jobId
        persist()
    }

    private func poll(_ id: PersistentIdentifier) async throws -> StepResult {
        let match = try current(id)
        let matchID = match.id
        let localJobID = match.cloudJobID
        match.status = .analyzing
        persist()
        if activities[id]?.phase != .analyzing { activities[id] = PipelineActivity(phase: .analyzing) }

        // The server's match status is the truth (the job may have finished while we were away).
        let service = try await scopedBackend(for: match, allowNew: false)
        let remote = try await service.getMatch(id: matchID)
        switch remote.status {
        case "done":
            try await fetchResults(id)
            return .finished
        case "failed":
            var info: String?
            if let jobID = localJobID ?? remote.celeryJobId {
                info = try? await service.pollJob(matchID: matchID, jobID: jobID).info
            }
            throw PipelineError.analysisFailed(info == "None" ? nil : info)
        case "uploading":
            // Never analysed (or the trigger was lost): trigger again; a 400 there means re-upload.
            return .next(.analyze)
        default:
            guard let jobID = localJobID ?? remote.celeryJobId else { return .next(.analyze) }
            try current(id).cloudJobID = jobID
            try context.save()
            let scopedPoller = JobPollingService(backend: service, options: poller.options)
            let outcome = try await scopedPoller.waitForCompletion(matchID: matchID, jobID: jobID) { [weak self] status in
                await self?.reportJob(status, id)
            }
            if case .failed(let info) = outcome { throw PipelineError.analysisFailed(info) }
            try await fetchResults(id)
            return .finished
        }
    }

    private func fetchResults(_ id: PersistentIdentifier) async throws {
        let initial = try current(id)
        let service = try await scopedBackend(for: initial, allowNew: false)
        let matchID = initial.id
        activities[id] = PipelineActivity(phase: .fetching)
        if let archive = try await service.getAnalysisArchive(matchID: matchID) {
            guard !archive.rallies.isEmpty else {
                throw PipelineError.analysisUnusable(analysisOutcomeMessage(.noRallies))
            }
            // JSON encoding and full-video archive I/O stay off the UI thread.
            let path = try await Task.detached(priority: .utility) {
                try AnalysisStore.save(archive, matchID: matchID)
            }.value
            let match = try current(id)
            match.analysisPath = path
            MatchAnalysisMapper.apply(archive, to: match)
        } else {
            do {
                let doc = try await service.getAnalysis(matchID: matchID)
                let match = try current(id)
                JobPollingService.apply(doc, to: match)
            } catch let error as APIError where Self.isMissingAnalysis(error) {
                // Older server without the v2 document: fall back to the legacy trajectory.
                let trajectory = try await service.getTrajectory(matchID: matchID)
                let videoURL = try current(id).localVideoURL
                let frameSize = await Self.frameSize(of: videoURL)
                let match = try current(id)
                JobPollingService.apply(trajectory, to: match, frameSize: frameSize)
            }
        }
        let match = try current(id)
        guard !match.rallies.isEmpty else {
            throw PipelineError.analysisUnusable(analysisOutcomeMessage(.noRallies))
        }
        match.status = .done
        match.pipelineStep = nil
        match.failureReason = nil
        match.failureRetryable = nil
        persist()
    }

    /// Retrying helps only when a stage the verdict depends on was interrupted. A clean
    /// "no shuttle" / "no rallies" is deterministic, so running the same video again can't change it.
    static func worthRetrying(_ analysis: MatchAnalysis) -> Bool {
        guard analysis.outcome.isRetryable else { return false }

        guard case .stageFailed(let stage, _, _) = analysis.outcome else { return false }

        // P2's stopped_after means the run ended early on purpose to retry from partial.
        // R4: any stopped_after whose stage failed retryably → retry, even if outcome != stopped_after.
        if case .string(let stoppedAfter) = analysis.diagnostics["stopped_after"],
           analysis.stageFailures.contains(where: { $0.stage == stoppedAfter && $0.retryable }) {
            return true
        }

        // Q's original logic: for enrichment stages, if rallies are empty but we have a valid track,
        // and detect/link succeeded, then retrying the enrichment stage won't help.
        if analysis.rallies.isEmpty, analysis.track != nil,
           !["detect", "link", "open"].contains(stage),
           !analysis.stageFailures.contains(where: { ["detect", "link"].contains($0.stage) }) {
            return false   // the shuttle stages ran fine and found nothing to build on
        }

        return true
    }

    // MARK: - Failure

    private func fail(_ id: PersistentIdentifier, at step: PipelineStep, error: Error) {
        guard let match = fetch(id) else { return }
        match.status = .failed
        match.failureReason = Self.failureReason(for: error)
        if match.failureRetryable == nil {
            match.failureRetryable = Self.isWorthRetrying(error)
        }
        match.pipelineStep = Self.resumeStep(after: error, at: step)
        if case .analysisFailed? = error as? PipelineError {
            var inputs = MatchInputs.load(matchID: match.id)
            if inputs.cloudReanalysisID != nil {
                // A terminal job cannot be revived by repeating its idempotency key.
                // Keep network-only retries on their original key; a failed job gets a new intent.
                inputs.cloudReanalysisID = UUID()
                try? inputs.save(matchID: match.id)
            }
        }
        persist()
        if Self.isAuthFailure(error) {
            NotificationCenter.default.post(name: .shuttlSessionExpired, object: nil)
        }
    }

    // MARK: - Progress reporting

    private func reportUpload(_ fraction: Double, _ id: PersistentIdentifier) {
        guard var activity = activities[id], activity.phase == .uploading else { return }
        let previous = activity.uploadFraction ?? 0
        guard fraction >= 1 || fraction - previous >= 0.01 || activity.uploadFraction == nil else { return }
        activity.uploadFraction = max(previous, min(fraction, 1))
        activities[id] = activity
    }

    private func reportJob(_ status: JobStatusResponse, _ id: PersistentIdentifier) {
        guard running[id] != nil else { return }
        var activity = activities[id] ?? PipelineActivity(phase: .analyzing)
        guard activity.phase == .analyzing else { return }
        activity.isQueued = status.state == "PENDING"
        if let percent = JobPollingService.progressPercent(from: status.info) { activity.analysisPercent = percent }
        if activities[id] != activity { activities[id] = activity }
    }

    // MARK: - SwiftData

    /// The live model, or `matchDeleted` if it is gone. Also a cancellation point.
    private func current(_ id: PersistentIdentifier) throws -> Match {
        try Task.checkCancellation()
        guard let match = fetch(id) else { throw PipelineError.matchDeleted }
        return match
    }

    private func fetch(_ id: PersistentIdentifier) -> Match? {
        if let match: Match = context.registeredModel(for: id) {
            return match.isDeleted ? nil : match
        }
        // Not loaded into this context yet (rare): a user has at most a few hundred matches.
        return (try? context.fetch(FetchDescriptor<Match>()))?.first { $0.persistentModelID == id }
    }

    private func persist() {
        do { try context.save() } catch { ShuttlLog.pipeline.error("save failed: \(error.localizedDescription, privacy: .public)") }
    }

    // MARK: - Policy (static, unit-tested)

    /// Where a match without a stored step resumes on the cloud pipeline.
    func inferredStep(for match: Match) -> PipelineStep {
        Self.inferredStep(for: match)
    }

    /// Server-path resume point.
    static func inferredStep(for match: Match) -> PipelineStep {
        match.cloudJobID != nil ? .poll : .create
    }

    /// Server-directed recoveries, each tried at most once per run.
    private static func heal(for error: Error, at step: PipelineStep) -> Heal? {
        guard case .serverError(let code, _)? = error as? APIError else { return nil }
        if code == 404 && step != .create { return .recreate }      // match gone (server DB reset)
        if code == 400 && step == .analyze { return .reupload }     // "视频尚未上传"
        return nil
    }

    /// The step "重试" should run: the one that failed, except that a failed or
    /// stalled server analysis is re-triggered rather than re-polled.
    static func resumeStep(after error: Error, at step: PipelineStep) -> PipelineStep {
        switch error as? PipelineError {
        case .analysisFailed?, .analysisUnusable?, .analysisStalled?: return .analyze
        default: return step
        }
    }

    private static func isMissingAnalysis(_ error: APIError) -> Bool {
        switch error {
        case .serverError(let code, _): return code == 404 || code == 400
        case .decodingError: return true
        default: return false
        }
    }

    /// Verdicts about the video's content: re-analysing the same file gives the same answer.
    static let contentVerdicts = [AnalysisOutcome.noShuttle, .noRallies, .cameraUnsteady].map(analysisOutcomeMessage)

    /// For `Match.failureRetryable`. Only a failure known to be deterministic is false;
    /// network, interruptions, stage errors and unknowns stay worth a retry.
    static func isWorthRetrying(_ error: Error) -> Bool {
        switch error as? PipelineError {
        case .invalidRecording?, .videoMissing?:
            return false
        case .analysisUnusable(let sentence)?:
            return !contentVerdicts.contains(sentence)
        case .analysisFailed(let info?)?:
            return !contentVerdicts.contains(where: info.contains)
        default:
            return true
        }
    }

    static func isAuthFailure(_ error: Error) -> Bool {
        switch error as? APIError {
        case .unauthorized?: return true
        case .serverError(401, _)?: return true
        default: return false
        }
    }

    /// One readable Chinese sentence for the failed-match UI.
    static func failureReason(for error: Error) -> String {
        if let error = error as? PipelineError {
            switch error {
            case .videoMissing:
                return "找不到这场比赛的本地视频文件"
            case .invalidRecording:
                return "录像文件为空，无法分析"
            case .analysisFailed(let info):
                guard let info, !info.isEmpty else { return "AI 分析没有成功：画面可能没拍全场地、光线太暗，或视频太短" }
                // The worker's "found nothing" verdicts are already the user sentence (tasks.py AnalysisUnusable).
                if let sentence = [analysisOutcomeMessage(.noShuttle), analysisOutcomeMessage(.noRallies)]
                    .first(where: info.contains) { return sentence }
                return "AI 分析失败：\(info.count > 120 ? String(info.prefix(120)) + "…" : info)"
            case .analysisUnusable(let sentence):
                return sentence
            case .analysisStalled:
                return "云端分析迟迟没有开始，请稍后点重试"
            case .matchDeleted:
                return "比赛已删除"
            case .originalAccountRequired:
                return "请登录这场比赛的原账号，并连接原分析服务器后重试"
            case .pendingRemoteCommand:
                return "这场比赛的云端删除或取消还在同步，请联网后重试"
            }
        }
        if isAuthFailure(error) { return "登录已过期，请重新登录后点重试" }
        if let error = error as? APIError {
            switch error {
            case .networkError(let underlying):
                return networkReason(underlying)
            case .timeout:
                return "连接分析服务器超时，请检查网络后点重试"
            case .uploadFailed(let reason):
                return "视频上传失败：\(reason)"
            case .serverError(let code, let message):
                return "服务器错误（\(code)）：\(message)"
            case .decodingError:
                return "服务器返回的数据无法解析，App 和服务器版本可能不一致"
            case .unauthorized:
                return "登录已过期，请重新登录后点重试"
            }
        }
        return error.localizedDescription
    }

    private static func networkReason(_ error: Error) -> String {
        let code = (error as? URLError)?.code
        switch code {
        case .cannotConnectToHost?, .cannotFindHost?, .notConnectedToInternet?, .dnsLookupFailed?:
            return "连不上分析服务器，请检查网络后点重试"
        case .networkConnectionLost?:
            return "网络连接中断，请恢复网络后点重试"
        default:
            return "网络错误：\(error.localizedDescription)"
        }
    }

    // MARK: - Platform helpers

    private static func frameSize(of url: URL?) async -> CGSize? {
        guard let url else { return nil }
        return await JobPollingService.uprightVideoSize(of: url)
    }

    // MARK: - Demo

    #if DEBUG
    /// Frozen progress for seeded demo matches so screenshots show the live states.
    func seedDemoActivity() {
        let matches = (try? context.fetch(FetchDescriptor<Match>())) ?? []
        let newestAnalyzing = matches.filter { $0.status == .analyzing }
            .max { $0.createdAt < $1.createdAt }?.persistentModelID
        for match in matches {
            let id = match.persistentModelID
            switch match.status {
            case .uploading:
                activities[id] = PipelineActivity(phase: .uploading, uploadFraction: 0.42)
            case .analyzing:
                activities[id] = id == newestAnalyzing
                    ? PipelineActivity(phase: .analyzing, analysisPercent: 63)
                    : PipelineActivity(phase: .analyzing, isQueued: true)
            default: break
            }
        }
    }
    #endif
}
