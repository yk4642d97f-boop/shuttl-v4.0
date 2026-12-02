import Foundation
import ShuttlCore
import ShuttlRuntime

/// Full analyses live under Documents/Analyses (JSON + a compact players side file, see
/// `AnalysisArchive`). `load` returns the analysis with the user's score corrections applied.
enum AnalysisStore {
    static let folderName = "Analyses"

    static func archive(documents: URL = VideoStore.documentsDirectory) -> AnalysisArchive {
        AnalysisArchive.standard(documents: documents)
    }

    /// Saves (keypoints dropped: nothing in the library reads them) and returns the
    /// Documents-relative path to persist on the match.
    static func save(_ analysis: MatchAnalysis, matchID: UUID, documents: URL = VideoStore.documentsDirectory) throws -> String {
        let url = try archive(documents: documents).save(analysis, matchID: matchID)
        return VideoStore.storedPath(for: url, documents: documents)
    }

    /// As analysed, without the user's corrections.
    static func loadOriginal(_ storedPath: String?, documents: URL = VideoStore.documentsDirectory) -> MatchAnalysis? {
        guard let url = VideoStore.resolve(storedPath, documents: documents) else { return nil }
        return try? AnalysisArchive.load(analysisAt: url)
    }

    static func load(_ storedPath: String?, documents: URL = VideoStore.documentsDirectory) -> MatchAnalysis? {
        guard let url = VideoStore.resolve(storedPath, documents: documents),
              let analysis = try? AnalysisArchive.load(analysisAt: url) else { return nil }
        return ScoreCorrections.load(forAnalysisAt: url).applied(to: analysis)
    }

    static func delete(_ storedPath: String?, documents: URL = VideoStore.documentsDirectory) {
        guard let url = VideoStore.resolve(storedPath, documents: documents) else { return }
        let fm = FileManager.default
        for file in [url, AnalysisArchive.playersURL(forAnalysis: url), ScoreCorrections.url(forAnalysisAt: url)] {
            try? fm.removeItem(at: file)
        }
    }
}

/// Cloud analysis stages → what the user reads.
enum AnalysisStageName {
    static func display(_ stage: String) -> String {
        switch stage {
        case "detect": return "识别羽毛球"
        case "link": return "连接飞行轨迹"
        case "calibrate": return "标定球场"
        case "players": return "追踪球员"
        case "hits": return "判断击球"
        case "reconstruct3d": return "计算落点和球速"
        case "rallies": return "划分回合"
        case "shots": return "识别球路"
        case "score": return "计分"
        case "done": return "整理结果"
        case "queued": return "云端排队中，很快开始"
        default: return "分析中"
        }
    }
}

/// MatchAnalysis → the app's SwiftData rows (same mapping as the server's /analysis
/// document: hit position normalised to the upright frame, hitter position in metres,
/// launch speed only when a 3-D flight was fitted).
enum MatchAnalysisMapper {
    @MainActor
    static func apply(_ analysis: MatchAnalysis, to match: Match) {
        if let context = match.modelContext { match.rallies.forEach(context.delete) }
        match.rallies = []
        let w = Double(max(analysis.meta.width, 1)), h = Double(max(analysis.meta.height, 1))
        for r in analysis.rallies {
            let rally = Rally(startFrame: r.startFrame, endFrame: max(r.endFrame, r.startFrame),
                              winner: PlayerSide(rawValue: r.winner.rawValue) ?? .unknown)
            for s in r.shots.sorted(by: { $0.hit.frame < $1.hit.frame }) {
                let nx = finite(s.hit.xyPx.x / w).map { Float(min(max($0, 0), 1)) } ?? 0.5
                let ny = finite(s.hit.xyPx.y / h).map { Float(min(max($0, 0), 1)) } ?? 0.5
                let pos = s.hitterPosWorld
                rally.shots.append(ShotPoint(
                    frameIndex: s.hit.frame,
                    xPx: nx, yPx: ny,
                    normalizedX: nx, normalizedY: ny,
                    xMeters: Float(pos.flatMap { finite($0.x) } ?? 0),
                    yMeters: Float(pos.flatMap { finite($0.y) } ?? 0),
                    speedKmh: Float(s.segment.flatMap { finite($0.speed0Kmh) } ?? 0),
                    shotType: ShotType(rawValue: s.shotType.legacy.rawValue) ?? .unknown
                ))
            }
            match.rallies.append(rally)
        }
    }

    private static func finite(_ x: Double) -> Double? { x.isFinite ? x : nil }
}
