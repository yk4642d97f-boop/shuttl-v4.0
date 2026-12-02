import CoreGraphics
import ShuttlPresent

/// CourtLockEngine state → what the record screen's framing overlay draws.
extension CourtLockDisplay {
    init(_ state: CourtLockState, mirrored: Bool = false) {
        let phase: Phase
        let title: String
        let message: String
        switch state {
        case .searching:
            phase = .searching
            title = state.title
            message = state.message
        case .candidate:
            phase = .candidate
            title = state.title
            message = state.message
        case .locked(_, let proj, _):
            if let advice = proj.framing.advice {
                phase = .warning
                title = "球场已识别，建议微调"
                message = advice.message
            } else {
                phase = .locked
                title = "已锁定球场，可开始录制"
                message = ""
            }
        case .lost:
            phase = .lost
            title = state.title
            message = state.message
        }
        var outline = state.projection?.outline
        if mirrored { outline = outline?.map { CGPoint(x: 1 - $0.x, y: $0.y) } }
        let lines: [ProjectedLine] = state.projection?.lines.map { line in
            let polylines = mirrored
                ? line.polylines.map { $0.map { CGPoint(x: 1 - $0.x, y: $0.y) } }
                : line.polylines
            return ProjectedLine(
                name: line.name,
                isNet: line.kind == .netTop || line.kind == .netPost,
                isOuter: line.kind == .boundary,
                polylines: polylines
            )
        } ?? []
        let size = state.projection.map { CGSize(width: $0.frameSize.width, height: $0.frameSize.height) } ?? .zero
        let highlighted = state.projection?.framing.highlightedLines ?? []
        self.init(phase: phase, title: title, message: message, outline: outline,
                  lines: lines, highlightedLines: highlighted, imageSize: size)
    }
}
