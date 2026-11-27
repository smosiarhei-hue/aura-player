// Path: Sonivo/MixPlanRealtimeTransitionRunner.swift
//
// Runs a MixPlanner mashup TransitionPlan on DualDeckAudioEngine.
// Used when AutoMix V2 / Neuro ownership is active; PlayerCore mirrors a
// vocal↔instrumental mashup via MashupLiveEQEnvelope + MashupLiveStyle
// for the live path (per-track algorithmic envelopes).

import AudioEngineCore
import Foundation
import MixModels
import MixPlanner

@MainActor
final class DualDeckMashupAudioAdapter: MashupTransitionAudio {
    private let engine: DualDeckAudioEngine

    init(engine: DualDeckAudioEngine) {
        self.engine = engine
    }

    func applyEffect(_ kind: FxKind, value: Float, param: Float?, bpm: Float, to deck: Deck) async {
        await engine.applyEffect(kind, value: value, param: param, bpm: bpm, to: deck)
    }

    func setRate(_ rate: Float, for deck: Deck) async {
        await engine.setRate(rate, for: deck)
    }

    func setPitchCents(_ cents: Float, for deck: Deck) async {
        await engine.setPitchCents(cents, for: deck)
    }

    func resetEffects(_ deck: Deck, preservingRate: Bool) async {
        await engine.resetEffects(deck, preservingRate: preservingRate)
    }

    func seek(_ deck: Deck, to timeSeconds: Double) async throws {
        try await engine.seek(deck, to: timeSeconds)
    }
}

/// Live PlayerCore mashup EQ offsets (10 bands: 31…16k ISO ladder).
/// Archetype-shaped sweeps so each pair gets a real mashup filter path, not a
/// flat fade. Gains stay within `EQGainLimits` (±15 dB).
enum MashupLiveEQEnvelope {
    static let bandCount = 10

    private static func ramp(_ progress: Double, from start: Double, to end: Double) -> Float {
        guard end > start else { return progress >= end ? 1 : 0 }
        return MashupLiveStyle.smoothstep((progress - start) / (end - start))
    }

    private static func clampDB(_ value: Float) -> Float {
        max(-15, min(15, value))
    }

    static func offsets(
        progress: Double,
        style: MashupLiveStyle = .fallback
    ) -> (outgoing: [Float], incoming: [Float]) {
        let p = min(1, max(0, progress))
        let bassAt = min(0.7, max(0.12, style.bassSwapAt))
        let holdUntil = min(0.75, max(bassAt + 0.05, style.vocalHoldUntil))
        let pocketUntil = min(0.95, max(holdUntil + 0.08, style.vocalPocketUntil))
        // Keep EQ handoff aligned with volume LAND (was clamped to 0.85 → dual-vocal gap).
        let handoff = min(0.94, max(holdUntil, style.isDuet ? style.handoffAt : style.automixLandProgress))
        let bassD = max(0.5, style.bassDepth)
        let pocketD = max(0.5, style.vocalPocketDepth)
        let hpfD = max(0.5, style.hpfDepth)
        let bodyD = max(0.4, style.bodyLift)

        let shaped: (outgoing: [Float], incoming: [Float])
        switch style.archetypeName {
        case "seamlessLoop":
            shaped = seamlessLoop(
                p: p, bassAt: bassAt, holdUntil: holdUntil, pocketUntil: pocketUntil,
                handoff: handoff, bassD: bassD, pocketD: pocketD, hpfD: hpfD, bodyD: bodyD
            )
        case "echoFreeze", "spaceReverb":
            shaped = echoFreeze(
                p: p, bassAt: bassAt, holdUntil: holdUntil, pocketUntil: pocketUntil,
                handoff: handoff, bassD: bassD, pocketD: pocketD, hpfD: hpfD, bodyD: bodyD
            )
        case "energyWash":
            shaped = energyWash(
                p: p, bassAt: bassAt, holdUntil: holdUntil, pocketUntil: pocketUntil,
                handoff: handoff, bassD: bassD, pocketD: pocketD, hpfD: hpfD, bodyD: bodyD
            )
        case "tapeStop":
            shaped = tapeStop(
                p: p, bassAt: bassAt, holdUntil: holdUntil, pocketUntil: pocketUntil,
                handoff: handoff, bassD: bassD, pocketD: pocketD, hpfD: hpfD, bodyD: bodyD
            )
        default:
            // dropSwap / beatStutter — sharp bass kill + clear vocal pocket.
            shaped = dropSwap(
                p: p, bassAt: bassAt, holdUntil: holdUntil, pocketUntil: pocketUntil,
                handoff: handoff, bassD: bassD, pocketD: pocketD, hpfD: hpfD, bodyD: bodyD
            )
        }

        if style.isDuet {
            return applyDuetGate(
                shaped,
                p: p,
                bassAt: bassAt,
                handoff: handoff,
                hpfD: hpfD
            )
        }
        guard style.oneVocalConflict else { return shaped }
        return applyOneVocalGate(
            shaped,
            p: p,
            bassAt: bassAt,
            handoff: handoff,
            pocketD: pocketD,
            hpfD: hpfD
        )
    }

    /// Lab Modern Duet on the live EQ path: keep A vocal presence, B full mix,
    /// LPF invite on B, HPF/echo-ish exit on A at LAND.
    /// Gentle presence only — heavy mid boosts made stream Duets muddy/uneven.
    private static func applyDuetGate(
        _ shaped: (outgoing: [Float], incoming: [Float]),
        p: Double,
        bassAt: Double,
        handoff: Double,
        hpfD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        var out = shaped.outgoing
        var inn = shaped.incoming
        // A: soft vocal focus through the stack; HPF carve after handoff.
        let stack = 1 - ramp(p, from: handoff - 0.02, to: min(0.96, handoff + 0.12))
        let land = ramp(p, from: handoff, to: min(1, handoff + 0.22))
        if out.count >= 10 {
            out[0] = clampDB(min(out[0], -11 * ramp(p, from: 0, to: bassAt))) // hand bass to B
            out[1] = clampDB(min(out[1], -9 * ramp(p, from: 0, to: bassAt)))
            out[2] = clampDB(min(out[2], -4 * ramp(p, from: 0.05, to: bassAt)))
            out[5] = clampDB(max(out[5], 1.8 * stack))
            out[6] = clampDB(max(out[6], 2.4 * stack))
            out[7] = clampDB(max(out[7], 1.6 * stack))
            out[3] = clampDB(min(out[3], -5 * hpfD * land))
            out[4] = clampDB(min(out[4], -7 * hpfD * land))
            out[8] = clampDB(min(out[8], -6 * land))
            out[9] = clampDB(min(out[9], -5 * land))
        }
        // B: soft LPF invite early, then open; light mid duck during dual stack.
        let invite = 1 - ramp(p, from: 0.02, to: max(0.18, bassAt))
        let dual = stack
        if inn.count >= 10 {
            inn[8] = clampDB(min(inn[8], -6 * invite))
            inn[9] = clampDB(min(inn[9], -8 * invite))
            inn[5] = clampDB(min(inn[5], -2.8 * dual))
            inn[6] = clampDB(min(inn[6], -3.6 * dual))
            inn[0] = clampDB(max(inn[0], 1.2 * ramp(p, from: bassAt * 0.4, to: bassAt + 0.1)))
        }
        return (out, inn)
    }

    /// Stem-bake path: beds are already instrumental + vocal. Still run an audible
    /// ONE BASS handoff + HPF dissolve into LAND (flat EQ left Automix feeling like
    /// a karaoke overlay with no DJ filter / bass swap).
    static func stemBakeOffsets(
        progress: Double,
        style: MashupLiveStyle
    ) -> (outgoing: [Float], incoming: [Float]) {
        let p = min(1, max(0, progress))
        let land = min(0.94, max(0.58, style.automixLandProgress))
        let bassAt = min(0.42, max(0.08, style.bassSwapAt))
        let hpfD = max(0.85, style.hpfDepth)
        let bassD = max(0.9, style.bassDepth)
        var out = Array(repeating: Float(0), count: bandCount)
        var inn = Array(repeating: Float(0), count: bandCount)
        // ONE BASS: cut A low end early so B kick owns the floor through the mashup.
        let bassKill = ramp(p, from: 0.0, to: bassAt)
        // HPF / air dissolve across the last ~1.5 bars into LAND.
        let exit = ramp(p, from: max(0.12, land - 0.24), to: land)
        let bed = 1 - ramp(p, from: land - 0.05, to: min(1, land + 0.06))
        // Soft LPF invite on B early, then open to dry vocal at LAND.
        let invite = 1 - ramp(p, from: 0.02, to: max(0.18, bassAt + 0.08))
        if out.count >= 10 {
            out[0] = clampDB(-11 * bassD * bassKill - 4 * exit)
            out[1] = clampDB(-9 * bassD * bassKill - 3 * exit)
            out[2] = clampDB(-5 * bassD * bassKill)
            out[3] = clampDB(-7.5 * hpfD * exit)
            out[4] = clampDB(-9.5 * hpfD * exit)
            out[8] = clampDB(-5.5 * exit)
            out[9] = clampDB(-4.5 * exit)
        }
        if inn.count >= 10 {
            inn[0] = clampDB(2.2 * bassD * bed)
            inn[1] = clampDB(1.5 * bassD * bed)
            inn[5] = clampDB(1.2 * bed)
            inn[6] = clampDB(1.6 * bed)
            inn[8] = clampDB(-7 * invite)
            inn[9] = clampDB(-9 * invite)
        }
        return (out, inn)
    }

    /// Apple Automix live EQ (no stem bake): A vocal isolate over B beat bed,
    /// then B lead releases at LAND. Matches IMG_7144 stem grammar.
    private static func applyOneVocalGate(
        _ shaped: (outgoing: [Float], incoming: [Float]),
        p: Double,
        bassAt: Double,
        handoff: Double,
        pocketD: Float,
        hpfD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        var out = shaped.outgoing
        var inn = shaped.incoming
        // A: ONE BASS early + smooth HPF dissolve into LAND (audible DJ filter-out, not a boxy notch).
        let outVocal = 1 - ramp(p, from: max(0.05, handoff - 0.14), to: min(1, handoff + 0.08))
        let outFilter = ramp(p, from: max(0.05, handoff - 0.30), to: handoff)
        let aBassKill = ramp(p, from: 0.0, to: max(0.04, bassAt))
        if out.count >= 10 {
            out[0] = clampDB(min(out[0], -16 * aBassKill))
            out[1] = clampDB(min(out[1], -13 * aBassKill))
            out[2] = clampDB(min(out[2], -8 * aBassKill))
            out[3] = clampDB(min(out[3], -6 * hpfD * outFilter))
            out[4] = clampDB(min(out[4], -8 * hpfD * outFilter))
            out[5] = clampDB(max(out[5], 1.1 * outVocal))
            out[6] = clampDB(max(out[6], 1.5 * outVocal))
            out[7] = clampDB(max(out[7], 1.0 * outVocal))
            out[8] = clampDB(min(out[8], -5.5 * hpfD * (1 - outVocal)))
            out[9] = clampDB(min(out[9], -4.5 * hpfD * (1 - outVocal)))
        }
        // B: open pocket and bass cleanly BEFORE LAND so resetTransitionEQOffsets() causes zero EQ snap.
        let bassEnd = min(max(0.08, handoff - 0.04), bassAt + 0.06)
        let bBassEnter = ramp(p, from: max(0.02, bassAt - 0.05), to: bassEnd)
        let openStart = min(max(bassAt + 0.04, handoff - 0.20), max(0.06, handoff - 0.06))
        let openEnd = max(openStart + 0.04, handoff - 0.02)
        let inInstr = 1 - ramp(p, from: openStart, to: openEnd)
        let inLeadFloor = clampDB(-5.5 * max(0.85, pocketD) * inInstr)
        if inn.count >= 10 {
            inn[0] = clampDB(min(inn[0], -18 * (1 - bBassEnter)))
            inn[1] = clampDB(min(inn[1], -14 * (1 - bBassEnter)))
            inn[5] = clampDB(min(inn[5], inLeadFloor * 0.85))
            inn[6] = clampDB(min(inn[6], inLeadFloor))
            inn[7] = clampDB(min(inn[7], inLeadFloor * 0.75))
            inn[8] = clampDB(min(inn[8], inLeadFloor * 0.4))
            inn[9] = clampDB(min(inn[9], inLeadFloor * 0.35))
        }
        return (out, inn)
    }

    /// Apple-style mashup: A bass dies so B kick owns the groove; A stays as
    /// instrumental layer; B vocals + instrumental play together on the grid.
    private static func dropSwap(
        p: Double, bassAt: Double, holdUntil: Double, pocketUntil: Double, handoff: Double,
        bassD: Float, pocketD: Float, hpfD: Float, bodyD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        // A: hand bass to B early; carve A toward instrumental outro.
        let outBass = clampDB(-12 * bassD * ramp(p, from: 0.00, to: bassAt * 0.9))
        let outHPFBody = clampDB(-10 * hpfD * ramp(p, from: 0.04, to: holdUntil))
        let outVocalDuck = clampDB(-12 * ramp(p, from: bassAt * 0.4, to: holdUntil))
        let outMidKeep = clampDB(3.0 * bodyD * (1 - ramp(p, from: holdUntil, to: pocketUntil)))
        let outMidDuck = clampDB(-9 * ramp(p, from: handoff, to: 0.98))
        let outAir = clampDB(-8 * ramp(p, from: handoff, to: 1.00))

        // B: bass locks the shared groove; vocals stay audible (light pocket only).
        let inBass = clampDB(-12 * bassD * (1 - ramp(p, from: bassAt * 0.28, to: bassAt + 0.18)))
        let inAirCut = clampDB(-6 * hpfD * (1 - ramp(p, from: 0.05, to: bassAt)))
        let inVocalSoft = clampDB(-6 * pocketD * (1 - ramp(p, from: 0.0, to: bassAt)))
        let inBodyLift = clampDB(5.5 * bodyD * ramp(p, from: 0.02, to: bassAt))
        let inPresence = clampDB(3.2 * (1 - ramp(p, from: handoff, to: pocketUntil)) * ramp(p, from: bassAt, to: handoff))

        return (
            [
                outBass,
                clampDB(outBass * 0.95),
                clampDB(outBass * 0.88),
                clampDB(outHPFBody * 0.7 + outMidKeep * 0.35 + outMidDuck * 0.25),
                clampDB(outHPFBody + outMidKeep * 0.45 + outMidDuck * 0.35),
                clampDB(outVocalDuck + outMidKeep * 0.55 + outMidDuck * 0.25),
                clampDB(outVocalDuck * 0.9 + outMidDuck * 0.25),
                clampDB(outVocalDuck * 0.85 + outMidDuck * 0.2),
                clampDB(outAir * 0.85),
                outAir
            ],
            [
                inBass,
                clampDB(inBass * 0.95),
                clampDB(inBass * 0.88),
                clampDB(inBodyLift * 0.7),
                clampDB(inBodyLift),
                clampDB(inVocalSoft * 0.55 + inPresence * 0.35),
                clampDB(inVocalSoft * 0.4 + inPresence * 0.7),
                clampDB(inVocalSoft * 0.35 + inPresence),
                clampDB(inAirCut * 0.85),
                inAirCut
            ]
        )
    }

    /// Soft dual-layer: shared grid, early bass from B, both mids audible together.
    private static func seamlessLoop(
        p: Double, bassAt: Double, holdUntil: Double, pocketUntil: Double, handoff: Double,
        bassD: Float, pocketD: Float, hpfD: Float, bodyD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        let outBass = clampDB(-13 * bassD * ramp(p, from: 0.04, to: bassAt))
        let outHPFBody = clampDB(-6 * hpfD * ramp(p, from: 0.10, to: holdUntil))
        let outVocalDuck = clampDB(-8 * ramp(p, from: holdUntil * 0.6, to: handoff))
        let outAir = clampDB(-5 * ramp(p, from: pocketUntil * 0.9, to: 1.00))

        let inBass = clampDB(-12 * bassD * (1 - ramp(p, from: bassAt * 0.4, to: bassAt + 0.15)))
        // Co-sing / mashup: keep B vocals mostly open.
        let inVocalSoft = clampDB(-4 * pocketD * (1 - ramp(p, from: 0.0, to: bassAt)))
        let inBodyLift = clampDB(4.0 * bodyD * ramp(p, from: 0.03, to: bassAt))
        let inAirCut = clampDB(-4 * hpfD * (1 - ramp(p, from: 0.05, to: bassAt)))

        return (
            [
                outBass,
                clampDB(outBass * 0.9),
                clampDB(outBass * 0.75),
                clampDB(outHPFBody * 0.7),
                clampDB(outHPFBody),
                outVocalDuck,
                clampDB(outVocalDuck * 0.85),
                clampDB(outVocalDuck * 0.75),
                clampDB(outAir * 0.85),
                outAir
            ],
            [
                inBass,
                clampDB(inBass * 0.9),
                clampDB(inBass * 0.75),
                clampDB(inBodyLift * 0.7),
                inBodyLift,
                clampDB(inVocalSoft * 0.5),
                clampDB(inVocalSoft * 0.75),
                inVocalSoft,
                clampDB(inAirCut * 0.85),
                inAirCut
            ]
        )
    }

    /// Delayed A dump with aggressive mid cut — space for echo/freeze feel.
    private static func echoFreeze(
        p: Double, bassAt: Double, holdUntil: Double, pocketUntil: Double, handoff: Double,
        bassD: Float, pocketD: Float, hpfD: Float, bodyD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        let lateBass = max(bassAt, handoff - 0.18)
        let outBass = clampDB(-14 * bassD * ramp(p, from: lateBass * 0.5, to: lateBass))
        let outMidCut = clampDB(-15 * hpfD * ramp(p, from: holdUntil * 0.6, to: handoff))
        let outVocalHold = clampDB(2.0 * (1 - ramp(p, from: holdUntil, to: handoff)))
        let outVocalDump = clampDB(-15 * ramp(p, from: handoff, to: min(1, pocketUntil)))
        let outAir = clampDB(-12 * ramp(p, from: handoff, to: 1.00))
        let outBody = clampDB(-13 * hpfD * ramp(p, from: lateBass, to: pocketUntil))

        let openEnd = max(holdUntil + 0.06, handoff - 0.02)
        let inBass = clampDB(-12 * bassD * (1 - ramp(p, from: min(lateBass, openEnd - 0.04), to: openEnd)))
        let inVocalPocket = clampDB(-11 * pocketD * (1 - ramp(p, from: max(0.08, openEnd - 0.16), to: openEnd)))
        let inBodyLift = clampDB(2.5 * bodyD * ramp(p, from: 0.2, to: lateBass) * (1 - ramp(p, from: max(0.08, openEnd - 0.16), to: openEnd)))
        let inAirCut = clampDB(-12 * hpfD * (1 - ramp(p, from: min(holdUntil, openEnd - 0.04), to: openEnd)))

        return (
            [
                outBass,
                clampDB(outBass * 0.9 + outBody * 0.15),
                clampDB(outBass * 0.8 + outBody * 0.25),
                clampDB(outMidCut * 0.7 + outBody * 0.7),
                clampDB(outMidCut + outBody),
                clampDB(outVocalHold + outVocalDump + outMidCut * 0.4),
                clampDB(outVocalHold * 0.85 + outVocalDump * 0.9),
                clampDB(outVocalHold * 0.7 + outVocalDump),
                clampDB(outAir * 0.9),
                outAir
            ],
            [
                inBass,
                clampDB(inBass * 0.92),
                clampDB(inBass * 0.85),
                clampDB(inBodyLift * 0.7),
                inBodyLift,
                clampDB(inVocalPocket * 0.85),
                clampDB(inVocalPocket * 0.95),
                inVocalPocket,
                clampDB(inAirCut * 0.9),
                inAirCut
            ]
        )
    }

    /// Balanced energy wash — filter sweep both ways, not equal-power dual vocals.
    private static func energyWash(
        p: Double, bassAt: Double, holdUntil: Double, pocketUntil: Double, handoff: Double,
        bassD: Float, pocketD: Float, hpfD: Float, bodyD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        let outBass = clampDB(-12 * bassD * ramp(p, from: 0.05, to: bassAt))
        let outHPF = clampDB(-14 * hpfD * ramp(p, from: 0.08, to: pocketUntil))
        let outVocal = clampDB(2.0 * (1 - ramp(p, from: holdUntil * 0.5, to: handoff))
            - 12 * ramp(p, from: handoff, to: 1.0))
        let outAir = clampDB(-7 * ramp(p, from: handoff, to: 1.00))

        let washEnd = max(holdUntil + 0.06, handoff - 0.02)
        let inBass = clampDB(-12 * bassD * (1 - ramp(p, from: min(bassAt, washEnd - 0.04), to: washEnd)))
        let inLPF = clampDB(-11 * hpfD * (1 - ramp(p, from: 0.05, to: washEnd)))
        let inVocalPocket = clampDB(-10 * pocketD * (1 - ramp(p, from: min(holdUntil, washEnd - 0.04), to: washEnd)))
        let inBody = clampDB(4.5 * bodyD * ramp(p, from: 0.04, to: bassAt) * (1 - ramp(p, from: min(holdUntil, washEnd - 0.04), to: washEnd)))

        return (
            [
                outBass,
                clampDB(outBass * 0.9 + outHPF * 0.1),
                clampDB(outBass * 0.75 + outHPF * 0.2),
                clampDB(outHPF * 0.7),
                clampDB(outHPF * 0.85),
                outVocal,
                clampDB(outVocal * 0.95 + outHPF * 0.15),
                clampDB(outVocal * 0.9 + outHPF * 0.25),
                clampDB(outAir * 0.9),
                outAir
            ],
            [
                inBass,
                clampDB(inBass * 0.9),
                clampDB(inBass * 0.75),
                clampDB(inBody * 0.7 + inLPF * 0.25),
                clampDB(inBody + inLPF * 0.35),
                clampDB(inVocalPocket * 0.85 + inLPF * 0.25),
                clampDB(inVocalPocket * 0.95 + inLPF * 0.2),
                clampDB(inVocalPocket + inLPF * 0.15),
                clampDB(inLPF * 0.75),
                clampDB(inLPF * 0.7)
            ]
        )
    }

    /// Tape-stop feel: progressive HPF + body collapse on A into the handoff.
    private static func tapeStop(
        p: Double, bassAt: Double, holdUntil: Double, pocketUntil: Double, handoff: Double,
        bassD: Float, pocketD: Float, hpfD: Float, bodyD: Float
    ) -> (outgoing: [Float], incoming: [Float]) {
        let outBass = clampDB(-12 * bassD * ramp(p, from: 0.00, to: bassAt * 0.9))
        let outCollapse = clampDB(-15 * hpfD * ramp(p, from: 0.10, to: handoff))
        let outVocal = clampDB(3.0 * (1 - ramp(p, from: holdUntil * 0.4, to: holdUntil))
            - 15 * ramp(p, from: holdUntil, to: pocketUntil))
        let outAir = clampDB(-14 * ramp(p, from: handoff * 0.8, to: 1.00))

        let inBass = clampDB(-12 * bassD * (1 - ramp(p, from: bassAt * 0.28, to: bassAt + 0.18)))
        let inVocalPocket = clampDB(-14 * pocketD * (1 - ramp(p, from: holdUntil, to: pocketUntil)))
        let inBody = clampDB(4.0 * bodyD * ramp(p, from: 0.05, to: bassAt) * (1 - ramp(p, from: holdUntil, to: pocketUntil)))
        let inAirCut = clampDB(-10 * (1 - ramp(p, from: holdUntil, to: 0.94)))

        return (
            [
                outBass,
                clampDB(outBass * 0.95 + outCollapse * 0.1),
                clampDB(outBass * 0.9 + outCollapse * 0.2),
                clampDB(outCollapse * 0.85),
                clampDB(outCollapse),
                clampDB(outVocal + outCollapse * 0.35),
                clampDB(outVocal * 0.9 + outCollapse * 0.35),
                clampDB(outVocal * 0.85 + outCollapse * 0.4),
                clampDB(outAir * 0.9),
                outAir
            ],
            [
                inBass,
                clampDB(inBass * 0.95),
                clampDB(inBass * 0.85),
                clampDB(inBody * 0.7),
                inBody,
                clampDB(inVocalPocket * 0.88),
                clampDB(inVocalPocket * 0.95),
                inVocalPocket,
                clampDB(inAirCut * 0.9),
                inAirCut
            ]
        )
    }

    static func isAudible(progress: Double, style: MashupLiveStyle = .fallback) -> Bool {
        let shaped = offsets(progress: progress, style: style)
        return shaped.outgoing.contains { abs($0) > 0.01 } || shaped.incoming.contains { abs($0) > 0.01 }
    }
}

@MainActor
final class MixPlanRealtimeTransitionRunner {
    private let engine: DualDeckAudioEngine

    init(engine: DualDeckAudioEngine) {
        self.engine = engine
    }

    /// Prefetch, play both decks, execute mashup FX timeline, then stop outgoing.
    func execute(
        _ plan: TransitionPlan,
        incomingURL: URL,
        outgoing: Deck = .a,
        incoming: Deck = .b
    ) async throws {
        do {
            try await engine.prepare(
                incoming,
                fileURL: incomingURL,
                startTimeSeconds: max(0, plan.bInStartSec)
            )
            await engine.resetEffects(outgoing)
            await engine.resetEffects(incoming)
            await engine.setRate(plan.rateA, for: outgoing)
            await engine.setRate(plan.rateB, for: incoming)
            await engine.setPitchCents(plan.pitchShiftCentsB, for: incoming)
            await engine.setGain(0, for: incoming)
            try await engine.play(outgoing)
            try await engine.play(incoming)

            if plan.aOutStartSec > 0.5 {
                try? await engine.seek(outgoing, to: plan.aOutStartSec)
            }

            let adapter = DualDeckMashupAudioAdapter(engine: engine)
            try await MashupTransitionExecutor(audio: adapter).execute(plan)

            try await ContinuousClock().sleep(for: .milliseconds(700))
            await engine.stop(outgoing)
            await engine.setRate(1, for: incoming)
            await engine.setPitchCents(0, for: incoming)
            await engine.resetEffects(incoming)
            await engine.setGain(1, for: incoming)
        } catch {
            await engine.stop(incoming)
            await engine.setGain(1, for: outgoing)
            await engine.setRate(1, for: outgoing)
            await engine.setPitchCents(0, for: outgoing)
            await engine.resetEffects(outgoing)
            throw error
        }
    }
}
