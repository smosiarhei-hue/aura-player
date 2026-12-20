import Foundation
import LiquidMix
import Observation
import UIKit

@Observable
@MainActor
final class LiquidMixRuntime {
    static let shared = LiquidMixRuntime()

    private(set) var modelStatusBadge: String?
    private(set) var storeSnapshot: LiquidMixStoreSnapshot?
    private(set) var lastTelemetry: LiquidMixTelemetry?
    private(set) var recentStyles: [LiquidMixTransitionStyle] = []

    private(set) var preparedPair: (outgoingID: UUID, incomingID: UUID)?
    private(set) var preparedPlan: LiquidMixTransitionPlan?
    private(set) var preparedRender: LiquidMixRenderResult?

    private var installed = false
    private var currentPrepKey: String?
    private var failedPrepKey: String?
    private var failedPrepCount = 0
    private var nextPrepRetryAt: Date?
    private var prepTask: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?

    private init() {}

    func install() {
        guard !installed else { return }
        installed = true
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task {
                await LiquidMixEncoderEngine.shared.unloadSessions()
                await MdxNetStemSeparator.shared.unloadSession()
                await LiquidMixBeatTracker.shared.unloadSession()
            }
        }
        Task { @MainActor [weak self] in
            self?.storeSnapshot = await LiquidMixModelStore.shared.snapshot()
        }
    }

    func refreshSnapshot() async {
        storeSnapshot = await LiquidMixModelStore.shared.snapshot()
    }

    func ensureModelsDownloadedIfNeeded(userInitiated: Bool = false) {
        if downloadTask != nil && !userInitiated { return }
        downloadTask?.cancel()
        downloadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let monitor = Task { @MainActor [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let snap = await LiquidMixModelStore.shared.snapshot()
                    self.storeSnapshot = snap
                    switch snap.state {
                    case .downloading(_, _, _, let frac):
                        let pct = Int((frac * 100).rounded())
                        self.modelStatusBadge = "LiquidMix · модели \(pct)%"
                    case .ready, .notDownloaded, .failed:
                        self.modelStatusBadge = nil
                    }
                    try? await Task.sleep(for: .milliseconds(450))
                }
            }
            let finalSnap = await LiquidMixModelStore.shared.ensureModelsDownloaded(forceRetry: userInitiated, userInitiated: userInitiated)
            monitor.cancel()
            self.storeSnapshot = finalSnap
            self.modelStatusBadge = nil
            self.downloadTask = nil
        }
    }

    func deleteDownloadedModels() async {
        await LiquidMixEncoderEngine.shared.unloadSessions()
        await MdxNetStemSeparator.shared.unloadSession()
        await LiquidMixBeatTracker.shared.unloadSession()
        await LiquidMixModelStore.shared.deleteDownloadedModels()
        await refreshSnapshot()
    }

    func prepareIfNeeded(
        outgoing: Track,
        incoming: Track,
        mode: TransitionMode,
        position: Double,
        outgoingDuration: Double
    ) {
        guard mode == .automix, outgoingDuration >= 10.0 else { return }

        // Ensure background Wi-Fi/network download starts once when AutoMix is active.
        if downloadTask == nil, storeSnapshot?.allReady != true {
            ensureModelsDownloadedIfNeeded(userInitiated: false)
        }

        let remaining = max(0, outgoingDuration - position)
        let leadWindow = outgoingDuration > 95.0 ? 78.0 : max(24.0, outgoingDuration * 0.78)
        guard remaining <= leadWindow else { return }

        let key = "\(outgoing.id.uuidString)->\(incoming.id.uuidString)"
        if currentPrepKey == key {
            return
        }
        if failedPrepKey == key {
            if failedPrepCount >= 3 { return }
            if let retryAt = nextPrepRetryAt, Date() < retryAt { return }
        }

        cancelPreparation(deletingTempFiles: true, resetRetry: false)
        currentPrepKey = key
        preparedPair = (outgoing.id, incoming.id)

        let recent = recentStyles
        let estOutDur = max(outgoingDuration, outgoing.duration)
        let estInDur = max(incoming.duration, 10.0)

        prepTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                async let outURLTask = PlayerCore.shared.materializeLocalAudio(for: outgoing)
                async let inURLTask = PlayerCore.shared.materializeLocalAudio(for: incoming)
                async let outLyricsTask = Self.fetchLyricCuesWithTimeout(for: outgoing, duration: estOutDur)
                async let inLyricsTask = Self.fetchLyricCuesWithTimeout(for: incoming, duration: estInDur)

                guard let outURL = await outURLTask, let inURL = await inURLTask else {
                    SonivoDiagnostics.log("[LiquidMix] Local audio unavailable for \(outgoing.title) → \(incoming.title)", tag: "AUTOMIX")
                    AutoMixSessionLog.shared.event("lmx.prep.no-audio pair=\(outgoing.title)->\(incoming.title)")
                    self.schedulePrepRetry(for: key)
                    return
                }
                guard !Task.isCancelled, self.currentPrepKey == key else { return }

                let outLyrics = await outLyricsTask
                let inLyrics = await inLyricsTask

                let tailDur = min(56.0, max(12.0, estOutDur * 0.65))
                let tailStart = max(0.0, estOutDur - tailDur)
                let headDur = min(56.0, max(12.0, estInDur * 0.65))

                async let outWinTask = LiquidMixAudioDecoder.decodeWindow(
                    from: outURL,
                    startSeconds: tailStart,
                    maxDurationSeconds: tailDur,
                    targetSampleRate: LiquidMixTransitionRenderer.renderSampleRate,
                    targetChannels: 2
                )
                async let inWinTask = LiquidMixAudioDecoder.decodeWindow(
                    from: inURL,
                    startSeconds: 0.0,
                    maxDurationSeconds: headDur,
                    targetSampleRate: LiquidMixTransitionRenderer.renderSampleRate,
                    targetChannels: 2
                )
                let outWin = try await outWinTask
                let inWin = try await inWinTask
                guard !Task.isCancelled, self.currentPrepKey == key else { return }

                async let outAnalysisTask = LiquidMixAnalyzer.analyzeOutgoingTail(
                    monoSamples: outWin.mono,
                    sampleRate: outWin.sampleRate,
                    windowStartSeconds: outWin.windowStartSec,
                    totalDurationSeconds: max(outWin.totalDurationSec, estOutDur)
                )
                async let inAnalysisTask = LiquidMixAnalyzer.analyzeIncomingHead(
                    monoSamples: inWin.mono,
                    sampleRate: inWin.sampleRate,
                    windowStartSeconds: 0.0,
                    totalDurationSeconds: max(inWin.totalDurationSec, estInDur)
                )
                let outAnalysis = await outAnalysisTask
                let inAnalysis = await inAnalysisTask
                guard !Task.isCancelled, self.currentPrepKey == key else { return }

                let baseline = LiquidMixAnalyzer.planTransition(
                    mode: .automix,
                    outgoing: outAnalysis,
                    incoming: inAnalysis,
                    allowBeatMatch: true,
                    recentStyles: recent,
                    outLyrics: outLyrics,
                    inLyrics: inLyrics
                )
                let refinedPlan = await LiquidMixEncoderEngine.shared.refine(
                    baseline: baseline,
                    outgoing: outAnalysis,
                    incoming: inAnalysis,
                    recentStyles: recent,
                    inLyrics: inLyrics,
                    outLyrics: outLyrics
                )
                guard !Task.isCancelled, self.currentPrepKey == key else { return }
                guard refinedPlan.shouldMix else { return }

                self.preparedPlan = refinedPlan
                SonivoDiagnostics.log(
                    "[LiquidMix] Plan ready: \(refinedPlan.style.displayName) · \(refinedPlan.phraseBars)т · trig=\(String(format: "%.1f", refinedPlan.mixTriggerOutSec))s · in=\(String(format: "%.1f", refinedPlan.incomingEntrySec))s · \(refinedPlan.source.rawValue)",
                    tag: "AUTOMIX"
                )
                AutoMixSessionLog.shared.event(
                    String(
                        format: "lmx.plan style=%@ bars=%d trig=%.1f in=%.1f dur=%.1f src=%@",
                        refinedPlan.style.displayName,
                        refinedPlan.phraseBars,
                        refinedPlan.mixTriggerOutSec,
                        refinedPlan.incomingEntrySec,
                        refinedPlan.durationSeconds,
                        refinedPlan.source.rawValue
                    )
                )

                let currentPos = PlayerCore.shared.playbackProgress
                let secUntilCutoff = max(0.0, refinedPlan.mixTriggerOutSec - currentPos)
                let allowStems = secUntilCutoff >= max(10.0, refinedPlan.blendDurationSeconds * 0.65)
                if !allowStems {
                    AutoMixSessionLog.shared.event(
                        String(format: "lmx.stems.skip budget=%.1fs blend=%.1fs", secUntilCutoff, refinedPlan.blendDurationSeconds)
                    )
                }

                let rendered = try await LiquidMixTransitionRenderer.render(
                    outgoingURL: outURL,
                    incomingURL: inURL,
                    plan: refinedPlan,
                    predecodedOutgoing: outWin,
                    predecodedIncoming: inWin,
                    enableStemSeparation: allowStems
                )
                guard !Task.isCancelled, self.currentPrepKey == key else {
                    try? FileManager.default.removeItem(at: rendered.renderedFileURL)
                    Self.removeTemporaryDryFileIfNeeded(rendered.dryIncomingURL)
                    return
                }

                self.failedPrepKey = nil
                self.failedPrepCount = 0
                self.nextPrepRetryAt = nil
                self.preparedRender = rendered
                self.lastTelemetry = LiquidMixTelemetry(
                    source: refinedPlan.source,
                    style: refinedPlan.style,
                    phraseBars: refinedPlan.phraseBars,
                    outgoingBpm: refinedPlan.outgoingBpm,
                    incomingBpm: refinedPlan.incomingBpm,
                    harmonyScore: refinedPlan.harmonyScore,
                    handoverFraction: refinedPlan.handoverFraction,
                    transitionDurationSec: rendered.transitionDurationSec,
                    usedKimVocalStems: rendered.usedKimVocalStems,
                    statusText: "Готов переход: \(refinedPlan.style.displayName) (\(refinedPlan.phraseBars) такт.)"
                )
                AutoMixSessionLog.shared.event(
                    String(
                        format: "lmx.render.ready dur=%.2fs inEnd=%.2fs kimVocal=%d neural=%d",
                        rendered.transitionDurationSec,
                        rendered.incomingEndPositionSec,
                        rendered.usedKimVocalStems ? 1 : 0,
                        rendered.usedNeuralMixer ? 1 : 0
                    )
                )
            } catch is CancellationError {
                return
            } catch {
                SonivoDiagnostics.log("[LiquidMix] Prep failed: \(error.localizedDescription)", tag: "AUTOMIX")
                AutoMixSessionLog.shared.event("lmx.prep.failed reason=\(error.localizedDescription)")
                self.schedulePrepRetry(for: key)
            }
        }
    }

    private func schedulePrepRetry(for key: String) {
        if currentPrepKey == key {
            currentPrepKey = nil
        }
        if failedPrepKey == key {
            failedPrepCount += 1
        } else {
            failedPrepKey = key
            failedPrepCount = 1
        }
        nextPrepRetryAt = Date().addingTimeInterval(4.0)
    }

    func consumePreparedRender(outgoingID: UUID, incomingID: UUID) -> (plan: LiquidMixTransitionPlan, render: LiquidMixRenderResult)? {
        guard let pair = preparedPair,
              pair.outgoingID == outgoingID,
              pair.incomingID == incomingID,
              let plan = preparedPlan,
              let render = preparedRender else {
            return nil
        }
        return (plan, render)
    }

    func recordCompletedTransition(_ plan: LiquidMixTransitionPlan, usedKimVocal: Bool) {
        recentStyles.append(plan.style)
        if recentStyles.count > 8 {
            recentStyles.removeFirst(recentStyles.count - 8)
        }
        lastTelemetry = LiquidMixTelemetry(
            source: plan.source,
            style: plan.style,
            phraseBars: plan.phraseBars,
            outgoingBpm: plan.outgoingBpm,
            incomingBpm: plan.incomingBpm,
            harmonyScore: plan.harmonyScore,
            handoverFraction: plan.handoverFraction,
            transitionDurationSec: plan.durationSeconds,
            usedKimVocalStems: usedKimVocal,
            statusText: "Выполнен: \(plan.style.displayName) · \(plan.phraseBars)т"
        )
    }

    func cancelPreparation(deletingTempFiles: Bool, resetRetry: Bool = true) {
        prepTask?.cancel()
        prepTask = nil
        currentPrepKey = nil
        if resetRetry {
            failedPrepKey = nil
            failedPrepCount = 0
            nextPrepRetryAt = nil
        }
        preparedPair = nil
        preparedPlan = nil
        if deletingTempFiles, let render = preparedRender {
            try? FileManager.default.removeItem(at: render.renderedFileURL)
            Self.removeTemporaryDryFileIfNeeded(render.dryIncomingURL)
        }
        preparedRender = nil
    }

    private static func removeTemporaryDryFileIfNeeded(_ url: URL) {
        let tmpPath = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let filePath = url.standardizedFileURL.path
        if filePath.hasPrefix(tmpPath) && url.lastPathComponent.hasPrefix("lmx-") {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private static func fetchLyricCuesWithTimeout(for track: Track, duration: Double) async -> LiquidMixLyricCues {
        await withTaskGroup(of: LiquidMixLyricCues?.self) { group in
            group.addTask {
                await Self.extractLyricCuesOnMain(for: track, duration: duration)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(2.0))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? LiquidMixLyricCues()
        }
    }

    private static func extractLyricCuesOnMain(for track: Track, duration: Double) async -> LiquidMixLyricCues? {
        guard let lyrics = try? await LyricsService.shared.fetchLyrics(for: track) else {
            return nil
        }
        let mapped = lyrics.lines.map { line in
            (startSec: line.startTime, endSec: line.endTime, text: line.text)
        }
        return LiquidMixAnalyzer.extractLyricCues(
            lines: mapped,
            isSynchronized: lyrics.isSynchronized,
            trackDurationSec: duration
        )
    }
}
