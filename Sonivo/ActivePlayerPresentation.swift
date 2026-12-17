// Path: Sonivo/ActivePlayerPresentation.swift

import Foundation
import Observation

@Observable
@MainActor
final class ActivePlayerPresentation {
    static let shared = ActivePlayerPresentation()

    private let legacy: PlayerCore
    private let router: PlaybackCommandRouter

    init(legacy: PlayerCore = .shared, router: PlaybackCommandRouter = .shared) {
        self.legacy = legacy
        self.router = router
    }

    var isV2Enabled: Bool { false }
    var currentTrack: Track? { legacy.currentTrack }
    var incomingTrack: Track? { legacy.incomingTrack }
    var transitionProgress: Double { AutoMixDJEngine.shared.transitionProgress }
    var displayTrack: Track? { legacy.displayTrack }
    var usesStreamingBackend: Bool { legacy.usesStreamingBackend }
    var isPlaying: Bool { legacy.isPlaying }
    var isLoading: Bool { router.isBusy }
    var isTransitionActive: Bool { AutoMixDJEngine.shared.isTransitionActive }
    var mashupPhaseLabel: String? {
        guard AutoMixDJEngine.shared.isTransitionActive else { return nil }
        return AutoMixDJEngine.shared.statusBadge
    }
    var progress: Double {
        if isTransitionActive { return legacy.playbackProgress }
        return legacy.displayProgress
    }
    var lyricsPresentationPosition: Double { legacy.lyricsPresentationPosition }
    var duration: Double {
        if isTransitionActive { return max(legacy.playbackDuration, 0.01) }
        return legacy.displayDuration
    }
    var scrubProgress: Double {
        isTransitionActive ? legacy.playbackProgress : progress
    }
    var scrubDuration: Double {
        isTransitionActive ? max(legacy.playbackDuration, 0.01) : duration
    }
    var bufferedProgress: Double? {
        guard legacy.usesStreamingBackend else { return nil }
        return legacy.streamBufferFraction > 0 ? legacy.streamBufferFraction : nil
    }
    var isBuffering: Bool { legacy.usesStreamingBackend && legacy.isPlaying && legacy.isStreamBuffering }
    var queue: [Track] {
        get { legacy.queue }
        set { legacy.queue = newValue }
    }

    func replaceUpcomingQueue(with tracks: [Track]) {
        let current = currentTrack
        var newQ: [Track] = []
        if let current {
            newQ.append(current)
            var seen = Set([current.id])
            for t in tracks where seen.insert(t.id).inserted {
                newQ.append(t)
            }
        } else {
            newQ = tracks
        }
        self.queue = newQ
    }

    var coverSwipePreviewTracks: (prev: Track?, next: Track?) { legacy.coverSwipePreviewTracks }
    var currentCodec: String? { legacy.currentCodec }
    var currentBitrate: Int? { legacy.currentBitrate }
    var audioQuality: AudioQuality { legacy.audioQuality }
    func selectQuality(_ quality: AudioQuality) { legacy.selectQuality(quality) }
    func formatted(_ seconds: Double) -> String { legacy.formatted(seconds) }

    var sleepTimerMinutes: Int? { legacy.sleepTimerMinutes }
    var sleepTimerRemaining: Double? { legacy.sleepTimerRemaining }
    var sleepTimerFormatted: String? { legacy.sleepTimerFormatted }
    func setSleepTimer(minutes: Int?) { legacy.setSleepTimer(minutes: minutes) }
    func extendSleepTimer(byMinutes: Int) { legacy.extendSleepTimer(byMinutes: byMinutes) }
    func cancelSleepTimer() { legacy.cancelSleepTimer() }

    var shuffle: Bool {
        get { legacy.shuffle }
        set { legacy.shuffle = newValue }
    }
    var repeatMode: RepeatMode {
        get { legacy.repeatMode }
        set { legacy.repeatMode = newValue }
    }

    var eqEnabled: Bool {
        get { legacy.eqEnabled }
        set { legacy.eqEnabled = newValue }
    }
    var eqGains: [Float] {
        get { legacy.eqGains }
        set { legacy.eqGains = newValue }
    }
    var eqHeadphonesOnly: Bool {
        get { legacy.eqHeadphonesOnly }
        set { legacy.eqHeadphonesOnly = newValue }
    }
    var isHeadphonesConnected: Bool { legacy.isHeadphonesConnected }
    var isEQEffectivelyActive: Bool { legacy.isEQEffectivelyActive }
    var spatialAudioEnabled: Bool {
        get { legacy.spatialAudioEnabled }
        set { legacy.spatialAudioEnabled = newValue }
    }
    var spatialAudioStatusText: String { legacy.spatialAudioStatusText }

    func togglePlay() { router.toggle() }
    func pause() { router.pause() }
    func resume() { router.play() }
    func previous() { router.previous() }
    func next() { router.next() }
    func reportWaveDislike(_ track: Track, isDisliked: Bool) {
        legacy.reportWaveDislike(track, isDisliked: isDisliked)
    }
    func seek(to seconds: Double) { router.seek(to: seconds) }
    func play(_ track: Track) { router.play(track, queue: queue) }
    func removeFromQueue(_ track: Track) { legacy.removeFromQueue(track) }
    func stopAndClear() { router.stopAndClear() }

    func observeTimeline() async {
        // PlayerCore pushes observable state directly on MainActor.
    }
}
