import Foundation

// MARK: - Transition Mode & Styles (1:1 parity with LiquidMixNet Mixer 11 classes)

public enum LiquidMixMode: String, Codable, Sendable {
    case off
    case gapless
    case crossfade
    case automix
}

public enum LiquidMixTransitionStyle: Int, Codable, Sendable, CaseIterable {
    case auto = 0
    case beatLockBlend = 1
    case instrumentalLoopBridge = 2
    case vocalSafeCut = 3
    case atmosphericEchoFade = 4
    case quickDropCut = 5
    case filterEchoSweep = 6
    case tapeStopDrop = 7
    case rhythmicBeatGate = 8
    case mashupVocalOverBeat = 9
    case mashupStemBridge = 10
    case mashupReverseOverBeat = 11

    public var styleIndex: Int {
        max(0, rawValue - 1)
    }

    public var displayName: String {
        switch self {
        case .auto: return "Авто (AI)"
        case .beatLockBlend: return "Beat Lock Blend"
        case .instrumentalLoopBridge: return "Loop Bridge"
        case .vocalSafeCut: return "Vocal Safe Cut"
        case .atmosphericEchoFade: return "Atmospheric Echo"
        case .quickDropCut: return "Quick Drop Cut"
        case .filterEchoSweep: return "Filter Echo Sweep"
        case .tapeStopDrop: return "Tape Stop Drop"
        case .rhythmicBeatGate: return "Rhythmic Gate"
        case .mashupVocalOverBeat: return "Vocal Over Beat"
        case .mashupStemBridge: return "Stem Bridge"
        case .mashupReverseOverBeat: return "Reverse Mashup"
        }
    }
}

public enum LiquidMixCurveSource: String, Codable, Sendable {
    case neural16Bar = "neural_16bar_mixer"
    case baselineHeuristic = "baseline_heuristic"
    case crossfadeFallback = "safe_crossfade"
}

// MARK: - LiquidMixNet v4 Encoder Profile (64-step beat-synchronous sequences)

public struct LiquidMixTrackProfile: Sendable {
    public static let steps = 64
    public static let inDim = 151
    public static let channels = 16

    public let seqOut: [Float]          // [64 * 151] end-aligned
    public let seqIn: [Float]           // [64 * 151] start-aligned
    public let outStepTimes: [Double]   // [64], NaN when step has no beat
    public let inStepTimes: [Double]    // [64]
    public let validBeats: Int
    public let bpm: Double
    public let keyIndex: Int            // 0..11 = 1A..12A, 12..23 = 1B..12B
    public let keyProb: Double
    public let beatTimes: [Double]
    public let downbeatTimes: [Double]

    public var camelotKey: String {
        LiquidMixBeatTracker.camelotString(from: keyIndex)
    }

    public init(
        seqOut: [Float],
        seqIn: [Float],
        outStepTimes: [Double],
        inStepTimes: [Double],
        validBeats: Int,
        bpm: Double,
        keyIndex: Int,
        keyProb: Double,
        beatTimes: [Double] = [],
        downbeatTimes: [Double] = []
    ) {
        self.seqOut = seqOut
        self.seqIn = seqIn
        self.outStepTimes = outStepTimes
        self.inStepTimes = inStepTimes
        self.validBeats = validBeats
        self.bpm = bpm
        self.keyIndex = keyIndex
        self.keyProb = keyProb
        self.beatTimes = beatTimes
        self.downbeatTimes = downbeatTimes
    }
}

// MARK: - 16-Channel Mixer Prediction

public struct LiquidMixPrediction: Sendable {
    public let chosenStyle: LiquidMixTransitionStyle
    public let styleIndex: Int
    public let styleProbs: [Float]          // [11]
    public let phraseBars: Int              // 2, 4, 8, or 16
    public let phraseBarsProbs: [Float]     // [4] -> [2, 4, 8, 16]
    public let outCueStep: Int
    public let inCueStep: Int
    public let loopMode: Int                // 0: off, 1: loop_out, 2: loop_in, 3: loop_both
    public let loopProbs: [Float]           // [4]
    public let curves: [Float]              // [64 * 16]

    public init(
        styleIndex: Int,
        styleProbs: [Float],
        phraseBars: Int,
        phraseBarsProbs: [Float],
        outCueStep: Int,
        inCueStep: Int,
        loopMode: Int,
        loopProbs: [Float],
        curves: [Float]
    ) {
        self.styleIndex = styleIndex
        self.chosenStyle = LiquidMixTransitionStyle(rawValue: styleIndex + 1) ?? .beatLockBlend
        self.styleProbs = styleProbs
        self.phraseBars = phraseBars
        self.phraseBarsProbs = phraseBarsProbs
        self.outCueStep = outCueStep
        self.inCueStep = inCueStep
        self.loopMode = loopMode
        self.loopProbs = loopProbs
        self.curves = curves
    }
}

// MARK: - Lyric Cues & Analysis Results

public struct LiquidMixLyricGap: Sendable {
    public let startSec: Double
    public let endSec: Double

    public init(startSec: Double, endSec: Double) {
        self.startSec = startSec
        self.endSec = endSec
    }
}

public struct LiquidMixLyricCues: Sendable {
    public let hasSyncedLyrics: Bool
    public let firstSungSeconds: Double
    public let estimatedLastSungEndSeconds: Double
    public let outroInstrumentalSeconds: Double
    public let hasRepeatedOutroPhrase: Bool
    public let repeatedOutroStartSeconds: Double
    public let firstHookStartSeconds: Double
    public let vocalGaps: [LiquidMixLyricGap]

    public init(
        hasSyncedLyrics: Bool = false,
        firstSungSeconds: Double = -1.0,
        estimatedLastSungEndSeconds: Double = 0.0,
        outroInstrumentalSeconds: Double = 0.0,
        hasRepeatedOutroPhrase: Bool = false,
        repeatedOutroStartSeconds: Double = 0.0,
        firstHookStartSeconds: Double = -1.0,
        vocalGaps: [LiquidMixLyricGap] = []
    ) {
        self.hasSyncedLyrics = hasSyncedLyrics
        self.firstSungSeconds = firstSungSeconds
        self.estimatedLastSungEndSeconds = estimatedLastSungEndSeconds
        self.outroInstrumentalSeconds = outroInstrumentalSeconds
        self.hasRepeatedOutroPhrase = hasRepeatedOutroPhrase
        self.repeatedOutroStartSeconds = repeatedOutroStartSeconds
        self.firstHookStartSeconds = firstHookStartSeconds
        self.vocalGaps = vocalGaps
    }
}

public struct LiquidMixAnalysisResult: Sendable {
    public let durationSeconds: Double
    public let rmsLevel: Double
    public let tailEndRmsRatio: Double
    public let lowEnergyRatio: Double
    public let vocalPresenceScore: Double
    public let estimatedBpm: Double
    public let beatConfidence: Double
    public let beatPhaseSeconds: Double
    public let suggestedOutroStartSeconds: Double
    public let suggestedEntrySeconds: Double
    public let usedFallback: Bool
    public let reason: String
    public let beats: [Double]
    public let downbeats: [Double]
    public let firstAudibleSeconds: Double
    public let contentEndSeconds: Double
    public let firstVocalSeconds: Double
    public let analyzerBackend: String
    public let repeatingVocalOutroSeconds: Double
    public let camelotKey: String?
    public let keyConfidence: Double
    public let liquidMix: LiquidMixTrackProfile?

    public init(
        durationSeconds: Double,
        rmsLevel: Double,
        tailEndRmsRatio: Double,
        lowEnergyRatio: Double,
        vocalPresenceScore: Double,
        estimatedBpm: Double,
        beatConfidence: Double,
        beatPhaseSeconds: Double,
        suggestedOutroStartSeconds: Double,
        suggestedEntrySeconds: Double,
        usedFallback: Bool = false,
        reason: String = "analyzed",
        beats: [Double] = [],
        downbeats: [Double] = [],
        firstAudibleSeconds: Double = 0.0,
        contentEndSeconds: Double = 0.0,
        firstVocalSeconds: Double = -1.0,
        analyzerBackend: String = "liquidmix_v4",
        repeatingVocalOutroSeconds: Double = 0.0,
        camelotKey: String? = nil,
        keyConfidence: Double = 0.0,
        liquidMix: LiquidMixTrackProfile? = nil
    ) {
        self.durationSeconds = durationSeconds
        self.rmsLevel = rmsLevel
        self.tailEndRmsRatio = tailEndRmsRatio
        self.lowEnergyRatio = lowEnergyRatio
        self.vocalPresenceScore = vocalPresenceScore
        self.estimatedBpm = estimatedBpm
        self.beatConfidence = beatConfidence
        self.beatPhaseSeconds = beatPhaseSeconds
        self.suggestedOutroStartSeconds = suggestedOutroStartSeconds
        self.suggestedEntrySeconds = suggestedEntrySeconds
        self.usedFallback = usedFallback
        self.reason = reason
        self.beats = beats
        self.downbeats = downbeats
        self.firstAudibleSeconds = firstAudibleSeconds
        self.contentEndSeconds = contentEndSeconds
        self.firstVocalSeconds = firstVocalSeconds
        self.analyzerBackend = analyzerBackend
        self.repeatingVocalOutroSeconds = repeatingVocalOutroSeconds
        self.camelotKey = camelotKey
        self.keyConfidence = keyConfidence
        self.liquidMix = liquidMix
    }
}

public struct LiquidMixTransitionPlan: Sendable {
    public var shouldMix: Bool
    public var style: LiquidMixTransitionStyle
    public var mixTriggerOutSec: Double
    public var preHoldSeconds: Double
    public var blendDurationSeconds: Double
    public var handoverFraction: Double
    public var incomingEntrySec: Double
    public var outgoingLoopTempoRatio: Float
    public var incomingTempoRatio: Float
    public var incomingGain: Float
    public var isBeatMatched: Bool
    public var useBeatLoop: Bool
    public var loopBeatsSeconds: Double
    public var matchedBpm: Double
    public var outgoingBpm: Double
    public var incomingBpm: Double
    public var harmonyScore: Float
    public var phraseBars: Int
    public var usedLiquidMix: Bool
    public var neuralMixerCurves: [Float]?
    public var mixerPrediction: LiquidMixPrediction?
    public var vocalCueReason: String
    public var outAnalysis: LiquidMixAnalysisResult
    public var inAnalysis: LiquidMixAnalysisResult
    public var source: LiquidMixCurveSource

    public var blendStartOutSeconds: Double { mixTriggerOutSec + preHoldSeconds }
    public var mixEndOutSeconds: Double { mixTriggerOutSec + preHoldSeconds + blendDurationSeconds }
    public var durationSeconds: Double { preHoldSeconds + blendDurationSeconds }

    public init(
        shouldMix: Bool,
        style: LiquidMixTransitionStyle,
        mixTriggerOutSec: Double,
        preHoldSeconds: Double,
        blendDurationSeconds: Double,
        handoverFraction: Double,
        incomingEntrySec: Double,
        outgoingLoopTempoRatio: Float,
        incomingTempoRatio: Float,
        incomingGain: Float,
        isBeatMatched: Bool,
        useBeatLoop: Bool,
        loopBeatsSeconds: Double,
        matchedBpm: Double,
        outgoingBpm: Double,
        incomingBpm: Double,
        harmonyScore: Float,
        phraseBars: Int,
        usedLiquidMix: Bool,
        neuralMixerCurves: [Float]?,
        mixerPrediction: LiquidMixPrediction?,
        vocalCueReason: String,
        outAnalysis: LiquidMixAnalysisResult,
        inAnalysis: LiquidMixAnalysisResult,
        source: LiquidMixCurveSource
    ) {
        self.shouldMix = shouldMix
        self.style = style
        self.mixTriggerOutSec = mixTriggerOutSec
        self.preHoldSeconds = preHoldSeconds
        self.blendDurationSeconds = blendDurationSeconds
        self.handoverFraction = handoverFraction
        self.incomingEntrySec = incomingEntrySec
        self.outgoingLoopTempoRatio = outgoingLoopTempoRatio
        self.incomingTempoRatio = incomingTempoRatio
        self.incomingGain = incomingGain
        self.isBeatMatched = isBeatMatched
        self.useBeatLoop = useBeatLoop
        self.loopBeatsSeconds = loopBeatsSeconds
        self.matchedBpm = matchedBpm
        self.outgoingBpm = outgoingBpm
        self.incomingBpm = incomingBpm
        self.harmonyScore = harmonyScore
        self.phraseBars = phraseBars
        self.usedLiquidMix = usedLiquidMix
        self.neuralMixerCurves = neuralMixerCurves
        self.mixerPrediction = mixerPrediction
        self.vocalCueReason = vocalCueReason
        self.outAnalysis = outAnalysis
        self.inAnalysis = inAnalysis
        self.source = source
    }
}

public struct LiquidMixNeuralStems: Sendable {
    public let sampleRate: Int
    public let vocalStereo: [Float]
    public let instrumentalStereo: [Float]
    public let frameCount: Int

    public init(sampleRate: Int, vocalStereo: [Float], instrumentalStereo: [Float]) {
        self.sampleRate = sampleRate
        self.vocalStereo = vocalStereo
        self.instrumentalStereo = instrumentalStereo
        self.frameCount = min(vocalStereo.count, instrumentalStereo.count) / 2
    }
}

public struct LiquidMixRenderResult: Sendable {
    public let renderedFileURL: URL
    public let dryIncomingURL: URL
    public let transitionStartOutSec: Double
    public let transitionDurationSec: Double
    public let incomingStartSec: Double
    public let incomingEndPositionSec: Double
    public let handoverFraction: Double
    public let usedNeuralMixer: Bool
    public let usedKimVocalStems: Bool
    public let style: LiquidMixTransitionStyle
    public let phraseBars: Int
    public let vocalCueReason: String

    public init(
        renderedFileURL: URL,
        dryIncomingURL: URL,
        transitionStartOutSec: Double,
        transitionDurationSec: Double,
        incomingStartSec: Double,
        incomingEndPositionSec: Double,
        handoverFraction: Double,
        usedNeuralMixer: Bool,
        usedKimVocalStems: Bool,
        style: LiquidMixTransitionStyle,
        phraseBars: Int,
        vocalCueReason: String
    ) {
        self.renderedFileURL = renderedFileURL
        self.dryIncomingURL = dryIncomingURL
        self.transitionStartOutSec = transitionStartOutSec
        self.transitionDurationSec = transitionDurationSec
        self.incomingStartSec = incomingStartSec
        self.incomingEndPositionSec = incomingEndPositionSec
        self.handoverFraction = handoverFraction
        self.usedNeuralMixer = usedNeuralMixer
        self.usedKimVocalStems = usedKimVocalStems
        self.style = style
        self.phraseBars = phraseBars
        self.vocalCueReason = vocalCueReason
    }
}

// MARK: - Model Store & Telemetry Status

public enum LiquidMixModelKind: String, CaseIterable, Sendable {
    case encoder = "liquidmixnet_v4.onnx"
    case mixer = "liquidmixnet_v4_mixer.onnx"
    case kimVocal2 = "Kim_Vocal_2.onnx"
    case beatThis = "beat_this_final0_q8.onnx"

    public var expectedByteSize: Int64 {
        switch self {
        case .encoder: return 108_725_369
        case .mixer: return 133_337_553
        case .kimVocal2: return 66_759_214
        case .beatThis: return 23_138_816
        }
    }

    public var expectedSHA256: String {
        switch self {
        case .encoder: return "390a9ad18b9f1980bc1ffafb50d4729fe096b95d41e9f650a5a9db29b9b0649d"
        case .mixer: return "bbc691dfd237e1d28dbb4cfaa44077ae045c9cb334a3cdd352ad066acb9b6fca3"
        case .kimVocal2: return "ce74ef3b6a6024ce44211a07be9cf8bc6d87728cc852a68ab34eb8e58cde9c8b"
        case .beatThis: return "7801f9c1adfd5ff193f37ececa3320bf1fda1ddee2bf7de341cea4c25ffd0acd"
        }
    }

    public var releaseURL: URL {
        URL(string: "https://github.com/smosiarhei-hue/aura-player/releases/download/liquidmix-models-v4/\(rawValue)")!
    }

    public var displayTitle: String {
        switch self {
        case .encoder: return "LiquidMixNet v4 Encoder"
        case .mixer: return "LiquidMixNet v4 Mixer (2–16 тактов)"
        case .kimVocal2: return "Kim Vocal 2 MDX-Net"
        case .beatThis: return "Beat This! Int8 Beat Tracker"
        }
    }
}

public enum LiquidMixStoreState: Sendable, Equatable {
    case notDownloaded
    case downloading(currentModel: String, completedCount: Int, totalCount: Int, fractionCompleted: Double)
    case ready
    case failed(String)
}

public struct LiquidMixModelPresence: Sendable, Identifiable {
    public let kind: LiquidMixModelKind
    public let isPresent: Bool
    public let isFromFilesDropIn: Bool
    public let actualBytes: Int64
    public var id: String { kind.rawValue }
}

public struct LiquidMixStoreSnapshot: Sendable {
    public let state: LiquidMixStoreState
    public let models: [LiquidMixModelPresence]
    public let modelsDirectory: URL
    public let filesDropInDirectory: URL

    public var allCoreReady: Bool {
        let map = Dictionary(uniqueKeysWithValues: models.map { ($0.kind, $0.isPresent) })
        return (map[.encoder] ?? false) && (map[.mixer] ?? false)
    }

    public var allReady: Bool {
        models.allSatisfy(\.isPresent)
    }
}

public struct LiquidMixTelemetry: Sendable {
    public let source: LiquidMixCurveSource
    public let style: LiquidMixTransitionStyle
    public let phraseBars: Int
    public let outgoingBpm: Double
    public let incomingBpm: Double
    public let harmonyScore: Float
    public let handoverFraction: Double
    public let transitionDurationSec: Double
    public let usedKimVocalStems: Bool
    public let statusText: String
    public let updatedAt: Date

    public init(
        source: LiquidMixCurveSource,
        style: LiquidMixTransitionStyle,
        phraseBars: Int,
        outgoingBpm: Double,
        incomingBpm: Double,
        harmonyScore: Float,
        handoverFraction: Double,
        transitionDurationSec: Double,
        usedKimVocalStems: Bool,
        statusText: String,
        updatedAt: Date = Date()
    ) {
        self.source = source
        self.style = style
        self.phraseBars = phraseBars
        self.outgoingBpm = outgoingBpm
        self.incomingBpm = incomingBpm
        self.harmonyScore = harmonyScore
        self.handoverFraction = handoverFraction
        self.transitionDurationSec = transitionDurationSec
        self.usedKimVocalStems = usedKimVocalStems
        self.statusText = statusText
        self.updatedAt = updatedAt
    }
}
