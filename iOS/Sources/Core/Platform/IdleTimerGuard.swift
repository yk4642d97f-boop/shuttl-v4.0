import UIKit

/// Keeps the screen awake while any holder needs it (the camera while it is live).
/// Auto-lock would background the app, which stops a recording; uploads continue in
/// the background URLSession and the analysis itself runs in the cloud.
@MainActor
enum IdleTimerGuard {
    private static var holders: [String: Int] = [:]

    static func acquire(_ reason: String) {
        holders[reason, default: 0] += 1
        apply()
    }

    static func release(_ reason: String) {
        guard let n = holders[reason] else { return }
        holders[reason] = n > 1 ? n - 1 : nil
        apply()
    }

    static var isHeld: Bool { !holders.isEmpty }

    private static func apply() {
        UIApplication.shared.isIdleTimerDisabled = !holders.isEmpty
    }
}
