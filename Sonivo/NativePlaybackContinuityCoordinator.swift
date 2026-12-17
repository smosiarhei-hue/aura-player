import Foundation

/// Single playback owner is always `PlayerCore.shared`; kept as a lightweight lifecycle hook.
@MainActor
final class NativePlaybackContinuityCoordinator {
    static let shared = NativePlaybackContinuityCoordinator()
    private var installed = false
    private init() {}

    func install() {
        guard !installed else { return }
        installed = true
    }
}
