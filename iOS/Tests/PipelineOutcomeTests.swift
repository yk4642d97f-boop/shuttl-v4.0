import SwiftData
import XCTest
import ShuttlCore
@testable import Shuttl

@MainActor
final class PipelineOutcomeTests: XCTestCase {
    private var container: ModelContainer!
    private var videoURL: URL!

    private static let fastPolling = JobPollingService.Options(
        interval: .milliseconds(1), maxBackoff: .milliseconds(2),
        pendingTimeout: .milliseconds(20), overallTimeout: .seconds(5), maxConsecutiveFailures: 3
    )

    override func setUp() async throws {
        let schema = Schema([Match.self, Rally.self, ShotPoint.self])
        container = try ModelContainer(for: schema, configurations: [ModelConfiguration(isStoredInMemoryOnly: true)])
        videoURL = VideoStore.newRecordingURL(now: Date(timeIntervalSince1970: Double.random(in: 1...1_000_000)))
        try Data(repeating: 7, count: 2048).write(to: videoURL)
    }

    override func tearDown() async throws {
        if let videoURL { try? FileManager.default.removeItem(at: videoURL) }
        container = nil
    }

    private static let meta = VideoMeta(fps: 60, width: 1920, height: 1080, nFrames: 600,
                                        timestamps: (0..<600).map { Double($0) / 60 })

    func testCloudEmptyRalliesArchiveFailsAsNotRetryable() async throws {
        let backend = MockBackend()
        await backend.set(archive: MatchAnalysis(meta: Self.meta))
        let p = MatchPipeline(context: container.mainContext, backend: backend,
                              pollOptions: Self.fastPolling, resumesAutomatically: true)
        let match = try p.ingestRecording(fileURL: videoURL, durationSeconds: 10, courtType: .singles)
        await p.waitUntilIdle()
        XCTAssertEqual(match.status, .failed)
        XCTAssertEqual(match.failureReason, analysisOutcomeMessage(.noRallies))
        XCTAssertEqual(match.failureRetryable, false)
        XCTAssertEqual(match.pipelineStep, .analyze, "retries re-trigger cloud analyze")
    }

    func testOutcomeClassifiesNoShuttleAndNoRalliesAndCameraUnsteady() {
        let noShuttle = MatchAnalysis(meta: Self.meta)
        XCTAssertEqual(noShuttle.outcome, .noShuttle)
        XCTAssertFalse(noShuttle.outcome.isRetryable)

        let validTrack = Track2D(
            t: Self.meta.timestamps,
            xy: Array(repeating: [100, 100], count: 600),
            conf: Array(repeating: 0.9, count: 600),
            visible: Array(repeating: true, count: 600),
            interpolated: Array(repeating: false, count: 600)
        )
        let noRallies = MatchAnalysis(meta: Self.meta, track: validTrack)
        XCTAssertEqual(noRallies.outcome, .noRallies)
        XCTAssertFalse(noRallies.outcome.isRetryable)

        var unsteady = MatchAnalysis(meta: Self.meta)
        unsteady.diagnostics["camera_motion"] = .object([
            "image_width": .number(1920),
            "search_px": .number(48),
            "shifts_px": .array(Array(repeating: .number(25), count: 8)),
            "correlations": .array(Array(repeating: .number(0.5), count: 8)),
        ])
        XCTAssertEqual(unsteady.outcome, .cameraUnsteady)
        XCTAssertFalse(unsteady.outcome.isRetryable)
    }

    func testPlayersRetryableWithValidTrackButNoRalliesDoesNotRetry() {
        let track = Track2D(
            t: Self.meta.timestamps,
            xy: Array(repeating: [100, 100], count: 600),
            conf: Array(repeating: 0.9, count: 600),
            visible: Array(repeating: true, count: 600),
            interpolated: Array(repeating: false, count: 600)
        )
        var analysis = MatchAnalysis(meta: Self.meta, track: track)
        let failure = StageFailure(stage: "players", message: "interrupted", domain: "cloud", code: 0, retryable: true)
        analysis.diagnostics[StageFailure.diagnosticsKey] = .array([failure.json])
        XCTAssertFalse(MatchPipeline.worthRetrying(analysis))
    }

    func testPlayersRetryableWithRalliesRemainsWorthRetrying() {
        var analysis = MatchAnalysis(meta: Self.meta, rallies: [RallyV2(startFrame: 100, endFrame: 200, winner: .near)])
        let failure = StageFailure(stage: "players", message: "interrupted", domain: "cloud", code: 0, retryable: true)
        analysis.diagnostics[StageFailure.diagnosticsKey] = .array([failure.json])
        XCTAssertTrue(MatchPipeline.worthRetrying(analysis))
    }

    func testSavedLibraryCopyDropsPoseKeypoints() throws {
        var analysis = MatchAnalysis(
            meta: Self.meta,
            players: [
                PlayerObservation(
                    frame: 0, trackID: 1, bbox: BBox(x1: 0, y1: 0, x2: 10, y2: 20), score: 0.9,
                    side: .near, footWorld: [-4, 0.5],
                    keypoints: Array(repeating: Keypoint(x: 1, y: 2, conf: 0.5), count: 17)
                )
            ],
            rallies: [RallyV2(startFrame: 100, endFrame: 200, winner: .near)]
        )
        analysis.diagnostics["keep"] = .bool(true)
        let docs = FileManager.default.temporaryDirectory.appendingPathComponent("slim-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: docs) }
        let path = try AnalysisStore.save(analysis, matchID: UUID(), documents: docs)
        let back = try XCTUnwrap(AnalysisStore.load(path, documents: docs))
        XCTAssertEqual(back.players.count, 1)
        XCTAssertNil(back.players[0].keypoints)
        XCTAssertEqual(back.players[0].footWorld, [-4, 0.5], "movement stats still have feet")
        XCTAssertEqual(back.rallies.count, 1)
    }
}
