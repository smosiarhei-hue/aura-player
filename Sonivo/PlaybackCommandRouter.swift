import Foundation
import MediaPlayer
import Observation

enum PlaybackOwner: String, Sendable {
    case legacy
}

@MainActor
@Observable
final class PlaybackCommandRouter {
    static let shared = PlaybackCommandRouter()
    private var installed = false
    private(set) var owner: PlaybackOwner = .legacy
    private(set) var isBusy = false

    private init() {}

    func install() {
        guard !installed else { return }
        installed = true
        owner = .legacy
        let center = MPRemoteCommandCenter.shared()
        let commands: [MPRemoteCommand] = [
            center.playCommand,
            center.pauseCommand,
            center.togglePlayPauseCommand,
            center.nextTrackCommand,
            center.previousTrackCommand,
            center.changePlaybackPositionCommand
        ]
        commands.forEach { $0.removeTarget(nil); $0.isEnabled = true }
        center.playCommand.addTarget { _ in
            Task { @MainActor in Self.shared.play() }
            return .success
        }
        center.pauseCommand.addTarget { _ in
            Task { @MainActor in Self.shared.pause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { _ in
            Task { @MainActor in Self.shared.toggle() }
            return .success
        }
        center.nextTrackCommand.addTarget { _ in
            Task { @MainActor in Self.shared.next() }
            return .success
        }
        center.previousTrackCommand.addTarget { _ in
            Task { @MainActor in Self.shared.previous() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in Self.shared.seek(to: event.positionTime) }
            return .success
        }
    }

    func selectionChanged() {
        isBusy = false
        owner = .legacy
    }

    func play(_ track: Track, queue: [Track], radio: Bool = false) {
        owner = .legacy
        isBusy = false
        PlayerCore.shared.play(track, newQueue: queue, radio: radio)
    }

    func play() {
        isBusy = false
        PlayerCore.shared.resume()
    }

    func pause() {
        isBusy = false
        PlayerCore.shared.pause()
    }

    func stopAndClear() {
        isBusy = false
        PlayerCore.shared.stopAndClear()
    }

    func toggle() {
        PlayerCore.shared.togglePlay()
    }

    func next() {
        PlayerCore.shared.next()
    }

    func previous() {
        PlayerCore.shared.previous()
    }

    func seek(to seconds: Double) {
        PlayerCore.shared.seek(to: seconds)
    }
}
