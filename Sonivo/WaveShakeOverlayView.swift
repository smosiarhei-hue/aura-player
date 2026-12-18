import SwiftUI
import CoreHaptics
import QuartzCore

/// One physical envelope drives both wave impulse modulation and Taptic intensity.
/// The legacy filename is kept for source compatibility.
enum ShaderImpulseTimeline {
    static let duration: TimeInterval = 2.6
    static let onsets: [TimeInterval] = [0.08, 0.60, 1.12, 1.64]
    static let strengths: [Float] = [0.85, 0.68, 0.52, 0.38]
    static let pulseDuration: TimeInterval = 0.46

    static func pulse(_ age: TimeInterval) -> Float {
        guard age >= 0, age < pulseDuration else { return 0 }
        // Gentle compression, physical impulse, then damped relaxation.
        if age < 0.09 { return Float(age / 0.09) }
        let release = (age - 0.09) / (pulseDuration - 0.09)
        return Float(exp(-4.0 * release) * (1 - release))
    }

    static func envelope(at elapsed: TimeInterval) -> Float {
        zip(onsets, strengths).reduce(Float(0)) { value, pair in
            max(value, pulse(elapsed - pair.0) * pair.1)
        }
    }

    static func visibility(at elapsed: TimeInterval) -> Double {
        min(1, max(0, elapsed / 0.12)) * min(1, max(0, (duration - elapsed) / 0.40))
    }
}

@MainActor
final class ShaderPhysicsHaptics {
    private var engine: CHHapticEngine?
    private var player: (any CHHapticPatternPlayer)?
    private var ownsVisualOverride = false

    /// Schedule haptics and return the matching monotonic visual epoch.
    func play(reduceMotion: Bool) -> TimeInterval {
        stop()
        guard !reduceMotion, SettingsStore.shared.hapticsEnabled,
              CHHapticEngine.capabilitiesForHardware().supportsHaptics else {
            return CACurrentMediaTime()
        }
        do {
            let engine = try CHHapticEngine()
            engine.playsHapticsOnly = true
            engine.isAutoShutdownEnabled = true
            engine.resetHandler = { [weak self] in
                Task { @MainActor in self?.stop() }
            }
            try engine.start()
            self.engine = engine
            let scale: Float
            switch SettingsStore.shared.musicHapticsIntensity {
            case .soft: scale = 0.45
            case .medium: scale = 0.75
            case .strong: scale = 1
            }
            let events = ShaderImpulseTimeline.onsets.map { onset in
                CHHapticEvent(eventType: .hapticContinuous,
                    parameters: [
                        CHHapticEventParameter(parameterID: .hapticIntensity, value: 1),
                        CHHapticEventParameter(parameterID: .hapticSharpness, value: 0.24)
                    ], relativeTime: onset, duration: ShaderImpulseTimeline.pulseDuration)
            }
            // Keep each curve below CoreHaptics' 16-point limit. The same sampled
            // compression/release envelope drives the shader on every display frame.
            let curves = zip(ShaderImpulseTimeline.onsets, ShaderImpulseTimeline.strengths).map { onset, strength in
                let ages: [TimeInterval] = [0, 0.025, 0.05, 0.075, 0.09, 0.12, 0.16, 0.20, 0.25, 0.30, 0.36, 0.42, 0.46]
                let points = ages.map { age in
                    return CHHapticParameterCurve.ControlPoint(relativeTime: age,
                        value: ShaderImpulseTimeline.pulse(age) * strength * scale)
                }
                return CHHapticParameterCurve(parameterID: .hapticIntensityControl,
                                               controlPoints: points, relativeTime: onset)
            }
            let pattern = try CHHapticPattern(events: events, parameterCurves: curves)
            let player = try engine.makePlayer(with: pattern)
            self.player = player
            MusicHapticsManager.core.setVisualOverride(true)
            ownsVisualOverride = true
            let epoch = CACurrentMediaTime() + 0.035
            try player.start(atTime: engine.currentTime + 0.035)
            return epoch
        } catch {
            stop()
            // Visuals continue on unsupported or temporarily unavailable hardware.
            return CACurrentMediaTime()
        }
    }

    func stop() {
        try? player?.stop(atTime: CHHapticTimeImmediate)
        player = nil
        engine?.stop(completionHandler: nil)
        engine = nil
        if ownsVisualOverride {
            MusicHapticsManager.core.setVisualOverride(false)
            ownsVisualOverride = false
        }
    }
}

/// Applies live Liquid Glass refraction, chromatic dispersion, and progressive blur
/// directly to the Home screen surface while the phone-shake wave crosses it.
struct DistortionWaveLensHostModifier: ViewModifier {
    let isActive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var session = DistortionWaveSession.shared

    private var interval: TimeInterval {
        1 / Double(min(120, max(60, UIScreen.main.maximumFramesPerSecond)))
    }

    func body(content: Content) -> some View {
        if isActive && scenePhase == .active && !reduceMotion {
            TimelineView(.animation(minimumInterval: interval, paused: !isActive)) { _ in
                let elapsed = max(0, CACurrentMediaTime() - session.activeEpoch)
                let style = DistortionWaveStyle.shakeDefault.adapted(forLightSurface: colorScheme == .light)
                content
                    .visualEffect { view, proxy in
                        let size = proxy.size
                        let origin = CGPoint(x: size.width * 0.5, y: min(size.height * 0.30, 260))
                        let front = DistortionWaveFront.evaluate(
                            elapsed: elapsed,
                            origin: origin,
                            startRadius: 56,
                            width: Double(size.width),
                            height: Double(size.height),
                            style: style
                        )
                        return view.layerEffect(
                            ShaderLibrary.distortionWaveLens(
                                .boundingRect,
                                .float4(Float(front.ox), Float(front.oy), Float(front.radius), Float(front.hold)),
                                .float4(Float(front.time), Float(front.energy), Float(front.swell), Float(front.gravity)),
                                .float4(Float(style.amplitude), Float(style.lensWidth), Float(style.aberration), Float(style.blur)),
                                .float2(Float(style.blurAhead), Float(style.blurBehind))
                            ),
                            maxSampleOffset: CGSize(width: 72, height: 72)
                        )
                    }
            }
        } else {
            content
        }
    }
}

struct ShaderShakeOverlayView: View {
    let isActive: Bool
    let triggerCount: Int
    let palette: [Color]
    let title: String
    let subtitle: String
    let onDismiss: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @State private var epoch: TimeInterval = 0
    @State private var haptics = ShaderPhysicsHaptics()

    private let particles = DistortionWaveParticle.makeParticles(style: .shakeDefault)

    private var interval: TimeInterval {
        1 / Double(min(120, max(60, UIScreen.main.maximumFramesPerSecond)))
    }

    private var resolvedPalette: (c0: Color, c1: Color, c2: Color, c3: Color, ahead: Color, behind: Color) {
        let isLight = colorScheme == .light
        let fallback: [Color] = isLight
            ? [
                Color(red: 0.16, green: 0.47, blue: 1.00),
                Color(red: 0.08, green: 0.31, blue: 0.78),
                Color(red: 0.71, green: 0.16, blue: 0.90),
                Color(red: 0.00, green: 0.63, blue: 0.90)
            ]
            : [
                Color(red: 0.16, green: 0.47, blue: 1.00),
                Color(red: 0.35, green: 0.78, blue: 1.00),
                Color(red: 0.71, green: 0.16, blue: 0.90),
                Color(red: 0.92, green: 0.39, blue: 0.63)
            ]
        let merged = palette + fallback
        let c0 = merged[0]
        let c1 = merged[1]
        let c2 = merged[2]
        let c3 = merged[3]
        let ahead = isLight
            ? Color(red: 0.24, green: 0.59, blue: 1.00)
            : Color(red: 0.59, green: 0.90, blue: 1.00)
        let behind = isLight
            ? Color(red: 0.12, green: 0.27, blue: 0.86)
            : Color(red: 0.35, green: 0.75, blue: 1.00)
        return (c0, c1, c2, c3, ahead, behind)
    }

    var body: some View {
        ZStack(alignment: .top) {
            if isActive && scenePhase == .active {
                if reduceMotion {
                    // Static alternative: no animated wave or vibration.
                    Color.clear
                } else {
                    TimelineView(.animation(minimumInterval: interval, paused: !isActive)) { _ in
                        let elapsed = max(0, CACurrentMediaTime() - epoch)
                        let impulse = ShaderImpulseTimeline.envelope(at: elapsed)
                        let isLight = colorScheme == .light
                        let style = DistortionWaveStyle.shakeDefault.adapted(forLightSurface: isLight)
                        let colors = resolvedPalette
                        ZStack {
                            Color.white
                                .visualEffect { content, proxy in
                                    let size = proxy.size
                                    let origin = CGPoint(x: size.width * 0.5, y: min(size.height * 0.30, 260))
                                    let front = DistortionWaveFront.evaluate(
                                        elapsed: elapsed,
                                        origin: origin,
                                        startRadius: 56,
                                        width: Double(size.width),
                                        height: Double(size.height),
                                        style: style
                                    )
                                    let boostedGlow = front.glow * (1.0 + Double(impulse) * 0.08)
                                    return content.colorEffect(
                                        ShaderLibrary.distortionWaveBand(
                                            .boundingRect,
                                            .float4(Float(front.ox), Float(front.oy), Float(front.radius), Float(front.hold)),
                                            .float4(Float(front.clearRadius), Float(front.hairClearRadius), Float(front.time), Float(front.swell)),
                                            .float4(Float(boostedGlow), Float(front.rim), Float(style.strength), isLight ? 1.0 : 0.0),
                                            .float4(Float(style.lead), Float(style.tail), Float(style.rimWidth), Float(style.rimSoftness)),
                                            .float4(Float(style.cornerRadius), Float(style.hairlineWidth), Float(style.hairlineOpacity), Float(style.hairlineWhite)),
                                            .color(colors.c0),
                                            .color(colors.c1),
                                            .color(colors.c2),
                                            .color(colors.c3),
                                            .color(colors.ahead),
                                            .color(colors.behind)
                                        )
                                    )
                                }

                            Canvas { context, size in
                                let origin = CGPoint(x: size.width * 0.5, y: min(size.height * 0.30, 260))
                                let front = DistortionWaveFront.evaluate(
                                    elapsed: elapsed,
                                    origin: origin,
                                    startRadius: 56,
                                    width: Double(size.width),
                                    height: Double(size.height),
                                    style: style
                                )
                                let dotBase = isLight ? Color(white: 0.06) : Color.white
                                for particle in particles {
                                    let spot = particle.spot(front: front, startRadius: 56, style: style)
                                    guard spot.alpha > 0.01 else { continue }
                                    guard spot.x >= -8, spot.x <= Double(size.width) + 8,
                                          spot.y >= -8, spot.y <= Double(size.height) + 8 else { continue }
                                    let r = spot.size
                                    let rect = CGRect(x: spot.x - r, y: spot.y - r, width: r * 2, height: r * 2)
                                    context.fill(Path(ellipseIn: rect), with: .color(dotBase.opacity(min(1.0, spot.alpha))))
                                }
                            }

                            radialCrestSheen(elapsed: elapsed, impulse: impulse)
                        }
                    }
                }
                VStack(spacing: 3) {
                    Text(title).font(SN.text(.subheadline, .bold))
                    Text(subtitle).font(SN.text(.caption2)).opacity(0.72)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 18).padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.top, 62)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .task(id: isActive ? triggerCount : -1) {
            guard isActive, scenePhase == .active else { return }
            let started = haptics.play(reduceMotion: reduceMotion)
            epoch = started
            DistortionWaveSession.shared.activeEpoch = started
            do {
                try await Task.sleep(for: .seconds(reduceMotion ? 0.7 : ShaderImpulseTimeline.duration + 0.035))
            } catch {
                haptics.stop()
                return
            }
            haptics.stop()
            onDismiss()
        }
        .onChange(of: isActive) { _, active in if !active { haptics.stop() } }
        .onChange(of: reduceMotion) { _, _ in haptics.stop(); onDismiss() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { haptics.stop(); onDismiss() }
        }
        .onDisappear { haptics.stop() }
    }

    private func radialCrestSheen(elapsed: TimeInterval, impulse: Float) -> some View {
        Color.white
            .visualEffect { content, _ in
                content.colorEffect(ShaderLibrary.radialShaderAnimation(
                    .boundingRect, .float(Float(elapsed)), .float(impulse)
                ))
            }
            // Screen blending only adds light; it cannot darken content below.
            .blendMode(.screen)
            .opacity(colorScheme == .dark ? ShaderImpulseTimeline.visibility(at: elapsed) * 0.05 : 0)
    }
}
