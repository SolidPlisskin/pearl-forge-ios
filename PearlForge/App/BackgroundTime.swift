import UIKit

/// Extra running time from iOS for work still going when you leave Pearl
/// Forge. It's only about half a minute, and iOS closes an app that is still
/// holding it when it runs out, so it's handed back then: the app is paused
/// instead, and carries on when you return.
@MainActor
final class BackgroundTime {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) {
            MainActor.assumeIsolated { self.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
