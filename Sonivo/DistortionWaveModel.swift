// Adapted from Distortion Waves 0.1.0 by Jakub Antalik (libraries.dev/waves), MIT License.
// Full notice: ThirdPartyNotices/DistortionWaves-LICENSE.md.

import Foundation
import CoreGraphics
import Observation

/// Shares the monotonic visual epoch between the live Home screen lens modifier
/// and the foreground color/rim/particle overlay so both layers stay frame-locked.
@Observable
@MainActor
final class DistortionWaveSession {
    static let shared = DistortionWaveSession()
    var activeEpoch: TimeInterval = 0
    private init() {}
}

nonisolated enum DistortionWaveMath {
    static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double {
        let span = b - a
        guard abs(span) > 1e-9 else { return x >= b ? 1.0 : 0.0 }
        let t = min(max((x - a) / span, 0.0), 1.0)
        return t * t * (3.0 - 2.0 * t)
    }

    static func bezierEase(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, at x: Double) -> Double {
        if x <= 0.0 { return 0.0 }
        if x >= 1.0 { return 1.0 }
        func sample(_ s: Double, _ a: Double, _ c: Double) -> Double {
            let r = 1.0 - s
            return 3.0 * r * r * s * a + 3.0 * r * s * s * c + s * s * s
        }
        var lo = 0.0
        var hi = 1.0
        for _ in 0..<24 {
            let mid = (lo + hi) * 0.5
            if sample(mid, x1, x2) < x {
                lo = mid
            } else {
                hi = mid
            }
        }
        return sample((lo + hi) * 0.5, y1, y2)
    }

    static func frontEase(_ x: Double) -> Double {
        bezierEase(0.22, 1.0, 0.36, 1.0, at: x)
    }

    static func rimEase(_ x: Double) -> Double {
        bezierEase(0.42, 0.0, 0.58, 1.0, at: x)
    }
}

nonisolated struct DistortionWaveStyle: Sendable {
    var anticipation: Double = 0.16
    var travel: Double = 1.68
    var launchGap: Double = 0.0
    var linger: Double = -0.22
    var rimFade: Double = 1.65
    var hairlineLinger: Double = 0.36
    var hairlineFade: Double = 1.45

    var pull: Double = 22.0
    var inhale: Double = 44.0
    var gatherGlow: Double = 0.32
    var gatherDots: Double = 1.0

    var amplitude: Double = 28.0
    var lensWidth: Double = 132.0
    var aberration: Double = 0.72
    var swell: Double = 18.0

    var blur: Double = 14.0
    var blurAhead: Double = 72.0
    var blurBehind: Double = 185.0

    var lead: Double = 104.0
    var tail: Double = 236.0
    var strength: Double = 0.90

    var rimWidth: Double = 14.0
    var rimStrength: Double = 0.84
    var rimSoftness: Double = 250.0
    var cornerRadius: Double = 52.0
    var rimPulse: Double = 0.60

    var hairlineWidth: Double = 1.5
    var hairlineOpacity: Double = 0.90
    var hairlineWhite: Double = 0.95

    var particleCount: Int = 89
    var particleSize: Double = 1.9
    var particleReach: Double = 120.0
    var particleFlight: Double = 24.0
    var particleGap: Double = 14.0
    var particleLife: Double = 2.25
    var particleSpread: Double = 0.76

    static let totalDuration: TimeInterval = 2.6
    static let shakeDefault = DistortionWaveStyle()

    /// Applies Distortion Waves' light-surface toning (`LIGHT = { colour: 0.6, blur: 0.35, trail: 0.5 }`).
    func adapted(forLightSurface isLight: Bool) -> DistortionWaveStyle {
        guard isLight else { return self }
        var copy = self
        copy.strength *= 0.6
        copy.rimStrength *= 0.6
        copy.hairlineOpacity *= 0.6
        copy.gatherGlow *= 0.6
        copy.blur *= 0.35
        copy.blurBehind *= 0.5
        return copy
    }
}

nonisolated struct DistortionWaveFront: Sendable {
    let ox: Double
    let oy: Double
    let radius: Double
    let moved: Double
    let time: Double
    let energy: Double
    let swell: Double
    let gravity: Double
    let glow: Double
    let clearRadius: Double
    let hairClearRadius: Double
    let rim: Double
    let sparkle: Double
    let flying: Double
    let launched: Bool
    let hold: Double

    static let coverZone: Double = 60.0
    private static let releaseDuration: Double = 0.22
    private static let gatheredGlowFactor: Double = 0.5
    private static let overshoot: Double = 100.0
    private static let settleStart: Double = 0.20
    private static let settleEnd: Double = 0.55

    static func evaluate(
        elapsed: TimeInterval,
        origin: CGPoint,
        startRadius: Double,
        width: Double,
        height: Double,
        style: DistortionWaveStyle
    ) -> DistortionWaveFront {
        let dur = DistortionWaveStyle.totalDuration
        let t = min(max(elapsed, 0.0), dur)
        let sinceLaunch = t - style.anticipation
        let gathered = DistortionWaveMath.smooth(0.0, max(style.anticipation, 0.001), t)
        let x = min(max(sinceLaunch / max(style.travel, 0.01), 0.0), 1.0)
        let moved = DistortionWaveMath.frontEase(x)

        let ox = Double(origin.x)
        let oy = Double(origin.y)
        let w = max(width, 1.0)
        let h = max(height, 1.0)

        var reach = 0.0
        for i in 0..<4 {
            let cx = (i & 1) != 0 ? w : 0.0
            let cy = (i & 2) != 0 ? h : 0.0
            reach = max(reach, hypot(cx - ox, cy - oy))
        }

        let crossed = reach + style.swell + coverZone
        let settling = 1.0 - DistortionWaveMath.smooth(settleStart, settleEnd, x)
        let launchRadius = startRadius + max(style.launchGap, 0.0)
        let radius: Double
        if sinceLaunch < 0.0 {
            radius = launchRadius + style.inhale * (1.0 - gathered)
        } else {
            radius = launchRadius + (crossed + overshoot - launchRadius) * moved
        }

        let gatheredGlow = min(gatheredGlowFactor * max(style.gatherGlow, 0.0), 1.0)
        let glow: Double
        if sinceLaunch < 0.0 {
            glow = gatheredGlow * gathered
        } else {
            glow = (gatheredGlow + (1.0 - gatheredGlow) * DistortionWaveMath.smooth(0.0, 0.07, x)) * settling
        }

        let clearStart = startRadius - style.rimSoftness
        let clearEnd = reach + style.rimSoftness + style.swell
        let clearRadius = clearStart + (clearEnd - clearStart)
            * DistortionWaveMath.rimEase((sinceLaunch - style.linger) / max(style.rimFade, 0.01))
        let hairClearRadius = clearStart + (clearEnd - clearStart)
            * DistortionWaveMath.rimEase((sinceLaunch - style.linger - style.hairlineLinger) / max(style.hairlineFade, 0.01))

        let energy = DistortionWaveMath.smooth(0.0, 0.05, x) * settling
        let swell = style.swell * DistortionWaveMath.smooth(0.0, 0.30, moved)
        let gravity = style.pull * gathered * (1.0 - DistortionWaveMath.smooth(0.0, releaseDuration, sinceLaunch))
        let rim = style.rimStrength
            * DistortionWaveMath.smooth(0.0, 0.10, x)
            * (1.0 - DistortionWaveMath.smooth(0.90, 1.0, t / dur))
        let sparkle = DistortionWaveMath.smooth(0.0, max(style.anticipation, 0.001) * 0.35, t)

        return DistortionWaveFront(
            ox: ox,
            oy: oy,
            radius: radius,
            moved: moved,
            time: t,
            energy: energy,
            swell: swell,
            gravity: gravity,
            glow: glow,
            clearRadius: clearRadius,
            hairClearRadius: hairClearRadius,
            rim: rim,
            sparkle: sparkle,
            flying: max(sinceLaunch, 0.0),
            launched: sinceLaunch > 0.0,
            hold: startRadius
        )
    }
}

nonisolated struct DistortionWaveSpot: Sendable {
    let x: Double
    let y: Double
    let alpha: Double
    let size: Double
}

nonisolated struct DistortionWaveParticle: Sendable {
    let index: Int
    let heading: Double
    let pace: Double
    let drift: Double
    let sway: Double
    let swayRate: Double
    let twinkleRate: Double
    let phase: Double
    let life: Double
    let size: Double
    let brightness: Double
    let hop: Double
    let hopOffset: Double

    private static func pHash(_ i: Int, _ n: Int, _ salt: Int) -> Double {
        let v = sin(Double(i) * 12.9898 + Double(n) * 78.233 + Double(salt) * 37.719) * 43758.5453
        return v - floor(v)
    }

    static func makeParticles(style: DistortionWaveStyle) -> [DistortionWaveParticle] {
        var out: [DistortionWaveParticle] = []
        out.reserveCapacity(max(0, style.particleCount))
        for k in 0..<max(0, style.particleCount) {
            let i = k + 1
            func scatter(_ step: Double) -> Double {
                let raw = Double(i) * step
                return raw - floor(raw)
            }
            let small = scatter(0.5497004779)
            out.append(DistortionWaveParticle(
                index: i,
                heading: scatter(0.7548776662) * 2.0 * .pi,
                pace: 0.35 + 0.72 * sqrt(scatter(0.8191725134)),
                drift: 15.0 + 50.0 * scatter(0.6710436067),
                sway: 3.0 + 11.0 * scatter(0.4142135624),
                swayRate: 2.5 + 3.5 * scatter(0.7320508076),
                twinkleRate: 8.0 + 12.0 * scatter(0.2360679775),
                phase: scatter(0.6180339887) * 2.0 * .pi,
                life: style.particleLife * (0.4 + 0.6 * scatter(0.6457513111)),
                size: style.particleSize * (0.55 + 0.45 * small * small),
                brightness: 0.3 + 0.7 * scatter(0.6055512755),
                hop: 0.16 + 0.14 * scatter(0.1231056256),
                hopOffset: scatter(0.472135955)
            ))
        }
        return out
    }

    func spot(front: DistortionWaveFront, startRadius: Double, style: DistortionWaveStyle) -> DistortionWaveSpot {
        let twinkle = 0.5 + 0.5 * sin(front.time * twinkleRate + phase)
        let glint = brightness * (0.7 + 0.3 * twinkle)
        let spread = min(max(style.particleSpread, 0.0), 1.0)

        if !front.launched {
            let hops = front.time / max(hop, 0.01) + hopOffset
            let count = Int(floor(hops))
            let along = hops - Double(count)
            let hopping = DistortionWaveMath.smooth(0.0, 0.25, along)
                * (1.0 - DistortionWaveMath.smooth(0.55, 1.0, along))
            let ending = 1.0 - DistortionWaveMath.smooth(style.anticipation * 0.75, style.anticipation, front.time)
            let alpha = front.sparkle * hopping * ending * glint * style.gatherDots
            let angle = Self.pHash(index, count, 1) * 2.0 * .pi
            let nearest = startRadius + style.particleGap + style.particleFlight
            let away = nearest + max(style.particleReach - nearest, 0.0) * Self.pHash(index, count, 2)
            let d = away - style.particleFlight * along * along
            return DistortionWaveSpot(
                x: front.ox + cos(angle) * d,
                y: front.oy + sin(angle) * d,
                alpha: alpha,
                size: size
            )
        }

        let burning = 1.0 - DistortionWaveMath.smooth(life * 0.55, life, front.flying)
        let alpha = burning * glint
        let swaying = sway * sin(swayRate * front.flying + phase) * min(front.flying / 0.25, 1.0)
        let d = startRadius + ((front.radius - startRadius) * pace + drift * front.flying) * spread
        let dx = cos(heading)
        let dy = sin(heading)
        return DistortionWaveSpot(
            x: front.ox + dx * d - dy * swaying,
            y: front.oy + dy * d + dx * swaying,
            alpha: alpha,
            size: size
        )
    }
}
