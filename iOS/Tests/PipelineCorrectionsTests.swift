import SwiftData
import XCTest
import simd
import ShuttlCore
import ShuttlRuntime
@testable import Shuttl

@MainActor
final class PipelineCorrectionsTests: XCTestCase {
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

    private func pipeline(_ backend: MockBackend = MockBackend()) -> MatchPipeline {
        MatchPipeline(context: container.mainContext, backend: backend,
                      pollOptions: Self.fastPolling, resumesAutomatically: true)
    }

    private static var sampleArchive: MatchAnalysis {
        let meta = VideoMeta(fps: 60, width: 1920, height: 1080, nFrames: 600,
                             timestamps: (0..<600).map { Double($0) / 60 })
        return MatchAnalysis(
            meta: meta,
            rallies: [
                RallyV2(startFrame: 10, endFrame: 120, winner: .near),
                RallyV2(startFrame: 200, endFrame: 360, winner: .unknown),
            ]
        )
    }

    func testCorrectionFlipsTheWinnerDropsANonRallyAndSurvivesReload() async throws {
        let backend = MockBackend()
        await backend.set(archive: Self.sampleArchive)
        let p = pipeline(backend)
        let match = try p.ingestRecording(fileURL: videoURL, durationSeconds: 10, courtType: .singles)
        await p.waitUntilIdle()
        XCTAssertEqual(match.status, .done)
        let first = Self.sampleArchive.rallies[0].startFrame
        let second = Self.sampleArchive.rallies[1].startFrame

        try await p.correctRally(match, startFrame: second, fix: .farWon)
        var rows = match.rallies.sorted { $0.startFrame < $1.startFrame }
        XCTAssertEqual(rows.map(\.winner), [.near, .far])
        let reloaded = try XCTUnwrap(AnalysisStore.load(match.analysisPath))
        XCTAssertEqual(reloaded.rallies[1].winner, .far)
        XCTAssertEqual(reloaded.rallies[1].outcomeSource, "user")
        XCTAssertFalse(reloaded.score.isEmpty, "the score is recomputed from the corrected rallies")
        XCTAssertEqual(AnalysisStore.loadOriginal(match.analysisPath)?.rallies[1].winner, .unknown,
                       "the AI's result is kept untouched")

        try await p.correctRally(match, startFrame: first, fix: .notARally)
        rows = match.rallies.sorted { $0.startFrame < $1.startFrame }
        XCTAssertEqual(rows.count, 1)

        await p.clearCorrections(match)
        XCTAssertEqual(match.rallies.count, 2)
        XCTAssertEqual(AnalysisStore.load(match.analysisPath)?.rallies[1].winner, .unknown)
        try await p.discard(match)
    }

    func testCameraHintAndCornersReachCloudTrigger() async throws {
        let backend = MockBackend()
        await backend.set(archive: Self.sampleArchive)
        let p = pipeline(backend)
        let hint = CameraModel.lookAt(eye: [-9, 0, 1.6], target: [0, 0, 0], focalPx: 1400,
                                      imageSize: ImageSize(width: 1920, height: 1080))
        let match = try p.ingestRecording(fileURL: videoURL, durationSeconds: 10, courtType: .doubles, cameraHint: hint)
        await p.waitUntilIdle()
        let firstInputs = await backend.lastInputs
        assertSameCamera(firstInputs?.cameraHint, hint)
        XCTAssertNil(firstInputs?.manualCorners)

        let taps: [String: CGPoint] = ["nb_ld": CGPoint(x: 0.9, y: 0.9), "nb_rd": CGPoint(x: 0.1, y: 0.9),
                                       "fb_ld": CGPoint(x: 0.7, y: 0.3), "fb_rd": CGPoint(x: 0.3, y: 0.3)]
        p.reanalyze(match, corners: taps)
        XCTAssertEqual(match.status, .analyzing)
        await p.waitUntilIdle()
        XCTAssertEqual(match.status, .done)
        let reInputs = try XCTUnwrap(await backend.lastInputs)
        XCTAssertEqual(reInputs.manualCorners?["nb_ld"], SIMD2(0.9, 0.9))
        assertSameCamera(reInputs.cameraHint, hint, "the lock hint is kept alongside the taps")
        XCTAssertNotNil(reInputs.cloudReanalysisID)
        try await p.discard(match)
        XCTAssertEqual(MatchInputs.load(matchID: match.id), MatchInputs(), "discard removes the inputs")
    }

    func testLensFocalAndMotionReachCloudAndSurviveReanalysis() async throws {
        let backend = MockBackend()
        await backend.set(archive: Self.sampleArchive)
        let p = pipeline(backend)
        let match = try p.ingestRecording(
            fileURL: videoURL, durationSeconds: 10, courtType: .singles,
            focalHintPx: 1412.5, cameraMovedAtSeconds: [14.2, 58.9]
        )
        await p.waitUntilIdle()
        let firstInputs = await backend.lastInputs
        XCTAssertEqual(firstInputs?.focalHintPx, 1412.5)
        XCTAssertEqual(firstInputs?.cameraMovedAtSeconds, [14.2, 58.9])
        p.reanalyze(match, corners: ["nb_ld": CGPoint(x: 0.9, y: 0.9), "nb_rd": CGPoint(x: 0.1, y: 0.9),
                                     "fb_ld": CGPoint(x: 0.7, y: 0.3), "fb_rd": CGPoint(x: 0.3, y: 0.3)])
        await p.waitUntilIdle()
        let secondInputs = await backend.lastInputs
        XCTAssertEqual(secondInputs?.focalHintPx, 1412.5, "the lens focal is kept with the taps")
        XCTAssertEqual(secondInputs?.cameraMovedAtSeconds, [14.2, 58.9])
        try await p.discard(match)
    }

    func testDiscardRemovesVideoAndArchiveToo() async throws {
        let backend = MockBackend()
        await backend.set(archive: Self.sampleArchive)
        let p = pipeline(backend)
        let match = try p.ingestRecording(fileURL: videoURL, durationSeconds: 10, courtType: .singles)
        await p.waitUntilIdle()
        let path = try XCTUnwrap(match.analysisPath)
        try await p.discard(match)
        XCTAssertFalse(FileManager.default.fileExists(atPath: videoURL.path), "no orphaned recordings")
        XCTAssertNil(AnalysisStore.load(path))
    }

    /// Same camera after a JSON round trip: it projects the court corners to the same pixels.
    private func assertSameCamera(_ got: CameraModel?, _ want: CameraModel, _ message: String = "",
                                  file: StaticString = #filePath, line: UInt = #line) {
        guard let got else { return XCTFail("no camera hint \(message)", file: file, line: line) }
        for corner: SIMD3<Double> in [[-6.7, -3.05, 0], [-6.7, 3.05, 0], [6.7, -3.05, 0], [6.7, 3.05, 0]] {
            let a = got.project(corner), b = want.project(corner)
            XCTAssertEqual(a.x, b.x, accuracy: 1e-6, message, file: file, line: line)
            XCTAssertEqual(a.y, b.y, accuracy: 1e-6, message, file: file, line: line)
        }
    }
}
