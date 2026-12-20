// Path: Sonivo/playbackaudiosession.swift

@preconcurrency import AVFoundation
import UIKit

@MainActor
final class PlaybackAudioSessionCoordinator {
    static let shared = PlaybackAudioSessionCoordinator()

    private var installed = false
    private var ownership = SonivoPlaybackOwnership()
    private var wasPlayingBeforeInterruption = false
    private var isInterrupted = false
    private var observers: [NSObjectProtocol] = []

    func install() {
        guard !installed else { return }
        installed = true
        // Wiring only — installing observers must never steal audio focus from another app.
        prepare()
        PlaybackCommandRouter.shared.install()
        AutoMixV2NowPlayingCenter.shared.install()

        let center = NotificationCenter.default

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { note in
            let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            Task { @MainActor in
                guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
                switch type {
                case .began:
                    if !self.isInterrupted {
                        self.wasPlayingBeforeInterruption = PlayerCore.shared.isPlaying
                        self.isInterrupted = true
                    }
                    self.ownership.interruptionBegan()
                    UIApplication.shared.endReceivingRemoteControlEvents()
                    PlayerCore.shared.relinquishSystemPlaybackSurface()
                    AutoMixV2NowPlayingCenter.shared.relinquishForOtherPlayback()
                    PlayerCore.shared.pause()
                case .ended:
                    self.isInterrupted = false
                    PlaybackAudioSessionCoordinator.shared.prepare()
                    let shouldResume = AVAudioSession.InterruptionOptions(rawValue: rawOptions).contains(.shouldResume)
                    self.ownership.interruptionEnded()
                    if SonivoPlaybackOwnership.mayResume(
                        systemShouldResume: shouldResume,
                        wasPlaying: self.wasPlayingBeforeInterruption,
                        otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying
                    ) {
                        PlayerCore.shared.resume()
                    }
                    self.wasPlayingBeforeInterruption = false
                @unknown default:
                    break
                }
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { note in
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt else { return }
            Task { @MainActor in
                guard let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
                if reason == .oldDeviceUnavailable {
                    PlaybackCommandRouter.shared.pause()
                }
                PlaybackAudioSessionCoordinator.shared.prepare()
                PlayerCore.shared.handleAudioRouteChange()
            }
        })

        observers.append(center.addObserver(
            forName: AVAudioSession.spatialPlaybackCapabilitiesChangedNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                PlaybackAudioSessionCoordinator.shared.prepare()
                PlayerCore.shared.handleSpatialPlaybackCapabilitiesChanged()
            }
        })

        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { _ in
            Task { @MainActor in
                PlayerCore.shared.handleEngineConfigurationChange()
            }
        })

        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                PlaybackAudioSessionCoordinator.shared.prepare()
                PlayerCore.shared.handleMediaServicesReset()
            }
        })

        observers.append(center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in PlaybackAudioSessionCoordinator.shared.prepare() }
        })

        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in PlayerCore.shared.releaseAudioSessionIfIdle() }
        })
        observers.append(center.addObserver(forName: UIApplication.willTerminateNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in PlayerCore.shared.releaseAudioSessionIfIdle() }
        })
    }

    func prepare() {
        configure(activate: false)
    }

    func activateForPlayback() {
        configure(activate: true)
    }

    func allowsSystemPlaybackPublication() -> Bool {
        let hadIntent = ownership.hasPlaybackIntent
        let allowed = ownership.allowsPublication(otherAudioPlaying: AVAudioSession.sharedInstance().isOtherAudioPlaying)
        if hadIntent, !ownership.hasPlaybackIntent {
            UIApplication.shared.endReceivingRemoteControlEvents()
        }
        return allowed
    }

    func deactivateWhenIdle() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
        } catch {
            // Already inactive or interrupted by another app.
        }
    }

    private func configure(activate: Bool) {
        let session = AVAudioSession.sharedInstance()
        let result = PlaybackAudioSessionSetup.configure(
            session: SystemPlaybackAudioSessionConfiguration(session: session),
            usesV2: false,
            activateSession: activate
        ) { error, step in
            SonivoDiagnostics.log("[AudioSession] \(step.rawValue) failed: \(error.localizedDescription)", tag: "AUDIO")
        }

        if activate, result.isActive {
            if !ownership.hasPlaybackIntent { UIApplication.shared.beginReceivingRemoteControlEvents() }
            ownership.activated()
        }
    }
}
