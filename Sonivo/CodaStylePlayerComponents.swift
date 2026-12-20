import SwiftUI
import UIKit

/// Clean-room SwiftUI/iOS 26 reimplementation of Coda-inspired Now Playing visual
/// components for Sonivo.
///
/// Intentionally decoupled from audio DSP, EQ, queue management, and haptics so it
/// can be previewed or wired into `PlayerScreenV2` without altering playback timing
/// or breaking existing Apple Music cover contract tests.

// MARK: - 0. Coda Motion Primitives

/// Motion curves and staggered control transitions matching Coda's portrait player.
/// Always collapses to `nil` when Reduce Motion is enabled.
@MainActor
enum CodaPageMotion {
    static func artwork(reduced: Bool) -> Animation? {
        reduced ? nil : .smooth(duration: 0.30)
    }

    static func lyricsSpatial(reduced: Bool) -> Animation? {
        reduced ? nil : .interpolatingSpring(mass: 1, stiffness: 350, damping: 40, initialVelocity: 0)
    }

    static func opacity(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: 0.18)
    }

    static func header(presented: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .smooth(duration: presented ? 0.40 : 0.24).delay(presented ? 0.08 : 0)
    }

    static func controlLayer(reduced: Bool, delay: Double) -> Animation? {
        reduced ? nil : .smooth(duration: 0.24).delay(delay)
    }
}

/// Damped spring parameters matching Coda's lyric line-change and timed-word scroll.
struct CodaLyricScrollSpring: Sendable {
    static let lineChange = Self(frequency: 10, dampingRatio: 0.9)

    let duration: TimeInterval
    private let frequency: Double
    private let dampingRatio: Double

    init(frequency: Double, dampingRatio: Double) {
        self.frequency = frequency
        self.dampingRatio = dampingRatio
        let attenuation = frequency * dampingRatio
        let oscillation = frequency * sqrt(max(1 - dampingRatio * dampingRatio, 0.0001))
        let envelope = hypot(1, attenuation / oscillation)
        duration = log(envelope / 0.005) / attenuation
    }

    static func timedWord(gap: TimeInterval) -> Self {
        guard gap.isFinite else { return .lineChange }
        let progress = min(max((gap - 0.20) / 0.55, 0), 1)
        let period = 0.48 + progress * 0.27
        return Self(frequency: 2 * .pi / period, dampingRatio: 0.90 - progress * 0.12)
    }

    func animation(duration targetDuration: TimeInterval) -> Animation {
        let clamped = max(targetDuration, 0.05)
        let speed = duration / clamped
        let scaledFrequency = frequency * speed
        let mass = 1.0
        let stiffness = scaledFrequency * scaledFrequency
        let damping = 2 * dampingRatio * scaledFrequency
        return .interpolatingSpring(mass: mass, stiffness: stiffness, damping: damping)
    }
}

/// Staggered slide/fade layer used by Coda's lyrics controls rows.
struct CodaStaggeredControlLayer: ViewModifier {
    let collapsed: Bool
    let offset: CGFloat
    let showDelay: Double
    let hideDelay: Double

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .offset(y: collapsed && !reduceMotion ? offset : 0)
            .opacity(collapsed ? 0 : 1)
            .animation(
                CodaPageMotion.controlLayer(
                    reduced: reduceMotion,
                    delay: collapsed ? hideDelay : showDelay
                ),
                value: collapsed
            )
    }
}

// MARK: - 1. Fluid Artwork Backdrop

/// Continuous artwork-driven drifting backdrop for both cover and lyrics modes.
/// Uses native SwiftUI `MeshGradient` over softly blurred artwork and stays paused
/// whenever playback stops, the scene leaves foreground, or Reduce Motion is enabled.
struct CodaFluidArtworkBackdrop: View {
    let artworkImage: UIImage?
    let paletteColors: [Color]
    let isPlaying: Bool
    var energy: Double = 0
    var darkOverlayOpacity: Double = 0.28

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase

    private var shouldAnimate: Bool {
        isPlaying && !reduceMotion && scenePhase == .active
    }

    private var resolvedPalette: [Color] {
        var colors = paletteColors
        if colors.isEmpty {
            colors = [
                Color(red: 0.16, green: 0.19, blue: 0.30),
                Color(red: 0.24, green: 0.14, blue: 0.26),
                Color(red: 0.08, green: 0.10, blue: 0.16)
            ]
        }
        while colors.count < 3 {
            colors.append(colors.last ?? .black)
        }
        return Array(colors.prefix(3))
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !shouldAnimate)) { timeline in
            let t = shouldAnimate ? timeline.date.timeIntervalSinceReferenceDate : 0
            let drift = CGFloat(sin(t * 0.28)) * 0.10
            let sway = CGFloat(cos(t * 0.21)) * 0.08
            let clampedEnergy = CGFloat(min(max(energy.isFinite ? energy : 0, 0), 1))
            let pulse = shouldAnimate ? clampedEnergy * 0.05 : 0
            let c = resolvedPalette

            ZStack {
                Color(red: 0.04, green: 0.04, blue: 0.06)

                if let artworkImage {
                    Image(uiImage: artworkImage)
                        .resizable()
                        .scaledToFill()
                        .scaleEffect(1.25 + pulse)
                        .blur(radius: 56, opaque: true)
                        .opacity(colorScheme == .dark ? 0.62 : 0.78)
                }

                MeshGradient(
                    width: 3,
                    height: 3,
                    points: [
                        [0.0, 0.0], [0.5 + Float(drift * 0.6), 0.0], [1.0, 0.0],
                        [0.0, 0.5 + Float(sway)], [0.5 + Float(sway * 0.8), 0.5 + Float(drift)], [1.0, 0.5 - Float(drift * 0.6)],
                        [0.0, 1.0], [0.5 - Float(drift * 0.5), 1.0], [1.0, 1.0]
                    ],
                    colors: [
                        c[0].opacity(0.68), c[1].opacity(0.46), c[2].opacity(0.60),
                        c[1].opacity(0.42), c[0].opacity(0.32 + Double(pulse * 2.0)), c[1].opacity(0.50),
                        c[2].opacity(0.72), c[0].opacity(0.54), c[2].opacity(0.76)
                    ],
                    smoothsColors: true
                )
                .blendMode(colorScheme == .dark ? .softLight : .overlay)

                Color.black.opacity(colorScheme == .dark ? darkOverlayOpacity : max(0, darkOverlayOpacity - 0.14))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 2. Portrait Artwork (Play/Pause Scale + Spring Pop + Shadow)

/// Rounded-square album cover with Coda-style pause shrink (0.74x), play bounce pop
/// (1.055x -> 1.0x), and adaptive depth shadow. Respects Reduce Motion.
struct CodaPortraitArtworkView: View {
    let image: UIImage?
    let isArtworkPage: Bool
    let isPlaying: Bool
    var cornerRadius: CGFloat = 12

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bounceScale: CGFloat = 1

    private var shouldBounce: Bool { isArtworkPage && isPlaying && !reduceMotion }
    private var restingScale: CGFloat {
        guard isArtworkPage else { return 1 }
        return isPlaying ? 1.0 : 0.74
    }
    private var shadowOpacity: Double { isArtworkPage ? (isPlaying ? 0.34 : 0.18) : 0 }
    private var shadowRadius: CGFloat { isArtworkPage ? (isPlaying ? 26 : 14) : 0 }
    private var shadowOffset: CGFloat { isArtworkPage ? (isPlaying ? 15 : 8) : 0 }

    var body: some View {
        Rectangle()
            .fill(Color.white.opacity(0.06))
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "music.note")
                        .font(.system(size: isArtworkPage ? 48 : 22, weight: .light))
                        .foregroundStyle(Color.white.opacity(0.32))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
            }
            .scaleEffect(restingScale * bounceScale)
            .shadow(color: Color.black.opacity(shadowOpacity), radius: shadowRadius, y: shadowOffset)
            .animation(reduceMotion ? nil : .smooth(duration: 0.44, extraBounce: 0), value: isPlaying)
            .task(id: shouldBounce) {
                await animatePlayPop()
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { resetBounce() }
            }
    }

    private func resetBounce() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            bounceScale = 1
        }
    }

    private func animatePlayPop() async {
        resetBounce()
        guard shouldBounce else { return }
        await Task.yield()
        guard !Task.isCancelled else { return }
        withAnimation(.easeOut(duration: 0.16)) {
            bounceScale = 1.055
        }
        do {
            try await Task.sleep(for: .milliseconds(160))
        } catch {
            return
        }
        guard !Task.isCancelled else { return }
        withAnimation(.spring(duration: 0.42, bounce: 0.24)) {
            bounceScale = 1
        }
    }
}

// MARK: - 3. Floating Glass Mini-Player Bar

/// Floating capsule mini-player inspired by Coda's `PlayerBar`:
/// artwork + title/favorite star/subtitle + compact transport + slim bottom scrubber line.
struct CodaFloatingMiniPlayerBar: View {
    let title: String
    let subtitle: String
    let artworkImage: UIImage?
    let isPlaying: Bool
    let isLiked: Bool
    let progressRatio: Double
    let onTapOpen: () -> Void
    let onTogglePlayPause: () -> Void
    let onNext: () -> Void
    var onToggleLike: (() -> Void)? = nil

    private var clampedProgress: CGFloat {
        CGFloat(min(max(progressRatio.isFinite ? progressRatio : 0, 0), 1))
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            HStack(spacing: 10) {
                Button(action: onTapOpen) {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.white.opacity(0.08))
                        .frame(width: 38, height: 38)
                        .overlay {
                            if let artworkImage {
                                Image(uiImage: artworkImage)
                                    .resizable()
                                    .aspectRatio(contentMode: .fill)
                            } else {
                                Image(systemName: "music.note")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                        }
                        .shadow(color: Color.black.opacity(0.14), radius: 3, y: 1)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Открыть плеер: \(title)")

                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 4) {
                        Button(action: onTapOpen) {
                            Text(title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        }
                        .buttonStyle(.plain)

                        if let onToggleLike {
                            Button(action: onToggleLike) {
                                Image(systemName: isLiked ? "star.fill" : "star")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(isLiked ? Color(red: 0.96, green: 0.75, blue: 0.14) : Color.secondary.opacity(0.65))
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(isLiked ? "Убрать из избранного" : "В избранное")
                        }
                    }
                    Button(action: onTapOpen) {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())

                HStack(spacing: 4) {
                    Button(action: onTogglePlayPause) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 38, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(isPlaying ? "Пауза" : "Воспроизвести")

                    Button(action: onNext) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(.primary)
                            .frame(width: 36, height: 38)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Следующий трек")
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 3)

            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.14))
                    Capsule()
                        .fill(Color.primary.opacity(0.85))
                        .frame(width: max(0, geo.size.width * clampedProgress))
                }
            }
            .frame(height: 2.5)
            .padding(.horizontal, 22)
            .padding(.bottom, 4)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .frame(height: 60)
        .glassEffect(.regular.interactive(), in: Capsule())
        .shadow(color: Color.black.opacity(0.18), radius: 14, y: 6)
        .padding(.horizontal, 16)
    }
}

// MARK: - 4. Now Playing Portrait Shell (Shared Artwork + Persistent Deck)

/// Coda-inspired full-screen portrait Now Playing shell:
/// - Shared `CodaFluidArtworkBackdrop` across cover and lyrics modes.
/// - Single artwork instance morphs between large rounded square and 72x72 lyrics header.
/// - Persistent bottom controls deck with optional 3s idle auto-hide while playing lyrics.
struct CodaPortraitNowPlayingShell<LyricsContent: View, ControlsContent: View>: View {
    let title: String
    let artist: String
    let artworkImage: UIImage?
    let paletteColors: [Color]
    let isPlaying: Bool
    var energy: Double = 0
    @Binding var showsLyrics: Bool
    let onDismiss: () -> Void
    @ViewBuilder let lyricsContent: () -> LyricsContent
    @ViewBuilder let controlsContent: () -> ControlsContent

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    @Namespace private var coverNamespace
    @State private var controlsHidden = false
    @State private var controlsActivityToken = 0

    private var morphAnimation: Animation? {
        reduceMotion ? nil : .smooth(duration: 0.44, extraBounce: 0.04)
    }

    var body: some View {
        GeometryReader { geo in
            let inset: CGFloat = geo.size.width < 600 ? 24 : min(72, geo.size.width * 0.06)
            let contentWidth = max(0, min(geo.size.width - inset * 2, 460))

            ZStack(alignment: .top) {
                CodaFluidArtworkBackdrop(
                    artworkImage: artworkImage,
                    paletteColors: paletteColors,
                    isPlaying: isPlaying,
                    energy: energy
                )

                VStack(spacing: 0) {
                    grabberHeader
                        .padding(.top, max(geo.safeAreaInsets.top, 12))
                        .padding(.bottom, 10)

                    if showsLyrics {
                        HStack(spacing: 12) {
                            CodaPortraitArtworkView(
                                image: artworkImage,
                                isArtworkPage: false,
                                isPlaying: isPlaying,
                                cornerRadius: 10
                            )
                            .matchedGeometryEffect(id: "codaSharedCover", in: coverNamespace)
                            .frame(width: 72, height: 72)

                            VStack(alignment: .leading, spacing: 3) {
                                Text(title)
                                    .font(.system(size: 18, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(artist)
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.72))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                withAnimation(morphAnimation) {
                                    showsLyrics = false
                                    controlsHidden = false
                                }
                            } label: {
                                Image(systemName: "photo")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Показать обложку")
                        }
                        .frame(width: contentWidth)
                        .padding(.bottom, 12)

                        lyricsContent()
                            .frame(maxWidth: contentWidth, maxHeight: .infinity)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                guard !voiceOverEnabled else { return }
                                withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) {
                                    controlsHidden.toggle()
                                }
                                controlsActivityToken &+= 1
                            }
                    } else {
                        Spacer(minLength: 12)

                        let side = max(0, min(contentWidth, geo.size.height * 0.44))
                        CodaPortraitArtworkView(
                            image: artworkImage,
                            isArtworkPage: true,
                            isPlaying: isPlaying,
                            cornerRadius: 12
                        )
                        .matchedGeometryEffect(id: "codaSharedCover", in: coverNamespace)
                        .frame(width: side, height: side)

                        Spacer(minLength: 18)

                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title)
                                    .font(.system(size: 22, weight: .bold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                Text(artist)
                                    .font(.system(size: 17, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.72))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button {
                                withAnimation(morphAnimation) {
                                    showsLyrics = true
                                    controlsActivityToken &+= 1
                                }
                            } label: {
                                Image(systemName: "quote.bubble")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .frame(width: 40, height: 40)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Показать текст песни")
                        }
                        .frame(width: contentWidth)
                        .padding(.bottom, 14)
                    }

                    controlsContent()
                        .frame(width: contentWidth)
                        .opacity(showsLyrics && controlsHidden ? 0 : 1)
                        .offset(y: showsLyrics && controlsHidden && !reduceMotion ? 24 : 0)
                        .allowsHitTesting(!(showsLyrics && controlsHidden))
                        .padding(.bottom, max(geo.safeAreaInsets.bottom, 16))
                        .animation(reduceMotion ? nil : .smooth(duration: 0.28), value: controlsHidden)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .ignoresSafeArea(.container, edges: .all)
        }
        .onChange(of: showsLyrics) { _, showing in
            if !showing { controlsHidden = false }
            controlsActivityToken &+= 1
        }
        .onChange(of: isPlaying) { _, _ in
            controlsHidden = false
            controlsActivityToken &+= 1
        }
        .task(id: controlsActivityToken) {
            guard showsLyrics, isPlaying, !controlsHidden, !voiceOverEnabled else { return }
            do {
                try await Task.sleep(for: .seconds(3))
            } catch {
                return
            }
            guard !Task.isCancelled, showsLyrics, isPlaying, !voiceOverEnabled else { return }
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.30)) {
                controlsHidden = true
            }
        }
    }

    private var grabberHeader: some View {
        Button(action: onDismiss) {
            Capsule()
                .fill(Color.white.opacity(0.42))
                .frame(width: 40, height: 5)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Свернуть плеер")
    }
}

// MARK: - 5. Coda Apple Music Lyrics Column

/// Clean-room SwiftUI/iOS 26 port of Coda's `AppleMusicLyricsColumn`:
/// - Font size: `min(48, max(36, 36 + (width - 600) * 0.035)).rounded()`
/// - Row spacing: `25 * fontSize / 36`, scroll anchor `y = 0.36`
/// - Opacity falloff: `1.0` active, `0.72` browsing/high-contrast, `0.30` past,
///   `max(0.30, 0.58 - abs(distance) * 0.055)` future
/// - Blur falloff: `min(3.5, abs(distance) * 0.65)` (0 when active, browsing, or high-contrast)
/// - Word-by-word highlight gradient when `LyricsWord` timestamps are available
/// - Follow spring: `CodaLyricScrollSpring.lineChange`
struct CodaAppleMusicLyricsView: View {
    let lyrics: Lyrics
    let currentTime: TimeInterval
    let isPlaying: Bool
    var bottomPadding: CGFloat = 72
    let onSeek: (TimeInterval) -> Void
    var onTapEmpty: (() -> Void)? = nil
    var onUserScroll: (() -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isUserScrolling = false
    @State private var resumeTask: Task<Void, Never>?
    @State private var seekTargetIndex: Int?

    private let anchor = UnitPoint(x: 0.5, y: 0.36)

    private var activeIndex: Int? {
        guard lyrics.isSynchronized else { return nil }
        let adjusted = currentTime - lyrics.offset
        var found: Int?
        for (idx, line) in lyrics.lines.enumerated() {
            if line.startTime <= adjusted + 0.05 {
                found = idx
            } else {
                break
            }
        }
        return found
    }

    private func primaryFontSize(width: CGFloat) -> CGFloat {
        min(48, max(36, 36 + (width - 600) * 0.035)).rounded()
    }

    var body: some View {
        GeometryReader { viewport in
            let fontSize = primaryFontSize(width: viewport.size.width)
            let rowSpacing = 25 * fontSize / 36
            let currentActive = activeIndex ?? 0

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    LazyVStack(alignment: .leading, spacing: rowSpacing) {
                        Color.clear
                            .frame(height: max(36, viewport.size.height * anchor.y * 0.6))
                            .contentShape(Rectangle())
                            .onTapGesture { onTapEmpty?() }

                        ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { index, line in
                            CodaLyricRowView(
                                line: line,
                                isActive: lyrics.isSynchronized && index == activeIndex,
                                isSeekTarget: index == seekTargetIndex,
                                distance: index - currentActive,
                                isBrowsing: isUserScrolling || !lyrics.isSynchronized,
                                increasedContrast: contrast == .increased,
                                fontSize: fontSize,
                                adjustedTime: currentTime - lyrics.offset,
                                reduceMotion: reduceMotion
                            ) {
                                seekTargetIndex = index
                                isUserScrolling = false
                                resumeTask?.cancel()
                                onSeek(max(0, line.startTime + lyrics.offset))
                                follow(index, proxy: proxy)
                                Task {
                                    try? await Task.sleep(for: .milliseconds(350))
                                    if seekTargetIndex == index { seekTargetIndex = nil }
                                }
                            }
                            .id(index)
                        }

                        Color.clear
                            .frame(height: max(120, viewport.size.height * 0.45 + bottomPadding))
                            .contentShape(Rectangle())
                            .onTapGesture { onTapEmpty?() }
                    }
                    .padding(.horizontal, 24)
                }
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.08),
                            .init(color: .black, location: 0.86),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
                .simultaneousGesture(
                    DragGesture(minimumDistance: 6)
                        .onChanged { _ in
                            isUserScrolling = true
                            resumeTask?.cancel()
                            onUserScroll?()
                        }
                        .onEnded { _ in
                            resumeTask?.cancel()
                            resumeTask = Task {
                                try? await Task.sleep(for: .seconds(3.5))
                                guard !Task.isCancelled else { return }
                                withAnimation(reduceMotion ? nil : .smooth(duration: 0.35)) {
                                    isUserScrolling = false
                                }
                                if let idx = activeIndex {
                                    follow(idx, proxy: proxy)
                                }
                            }
                        }
                )
                .onChange(of: activeIndex) { _, newIndex in
                    guard !isUserScrolling, let newIndex else { return }
                    follow(newIndex, proxy: proxy)
                }
                .onAppear {
                    if let idx = activeIndex {
                        proxy.scrollTo(idx, anchor: anchor)
                    }
                }
            }
        }
        .onDisappear { resumeTask?.cancel() }
    }

    private func follow(_ index: Int, proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(index, anchor: anchor)
        } else {
            let spring = CodaLyricScrollSpring.lineChange
            withAnimation(spring.animation(duration: spring.duration)) {
                proxy.scrollTo(index, anchor: anchor)
            }
        }
    }
}

private struct CodaLyricRowView: View {
    let line: LyricsLine
    let isActive: Bool
    let isSeekTarget: Bool
    let distance: Int
    let isBrowsing: Bool
    let increasedContrast: Bool
    let fontSize: CGFloat
    let adjustedTime: TimeInterval
    let reduceMotion: Bool
    let onTap: () -> Void

    private var clampedDistance: Int { min(max(distance, -6), 6) }

    private var rowOpacity: Double {
        if isActive || isSeekTarget { return 1.0 }
        if isBrowsing || increasedContrast { return 0.72 }
        return clampedDistance < 0
            ? 0.30
            : max(0.30, 0.58 - Double(abs(clampedDistance)) * 0.055)
    }

    private var rowBlur: CGFloat {
        guard !isActive, !isSeekTarget, !isBrowsing, !increasedContrast else { return 0 }
        return min(3.5, CGFloat(abs(clampedDistance)) * 0.65)
    }

    private var wordProgress: Double {
        guard isActive, let words = line.words, !words.isEmpty else {
            return isActive ? 1.0 : 0.0
        }
        guard let first = words.first?.startTime,
              let last = words.last?.endTime,
              last > first else {
            return 1.0
        }
        return min(max((adjustedTime - first) / (last - first), 0), 1)
    }

    private var alignment: HorizontalAlignment { line.isDuet ? .trailing : .leading }
    private var textAlignment: TextAlignment { line.isDuet ? .trailing : .leading }

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: alignment, spacing: 6) {
                if let roman = line.romanText, !roman.isEmpty {
                    Text(roman)
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color.white.opacity(isActive ? 0.76 : 0.25))
                        .multilineTextAlignment(textAlignment)
                }

                lineTextView
                    .font(.system(size: line.isBG ? fontSize * 0.68 : fontSize, weight: .bold))
                    .multilineTextAlignment(textAlignment)
                    .scaleEffect(isActive && !reduceMotion ? 1.0 : 0.96, anchor: line.isDuet ? .trailing : .leading)

                if let translation = line.translatedText, !translation.isEmpty {
                    Text(translation)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(Color.white.opacity(isActive ? 0.76 : 0.25))
                        .multilineTextAlignment(textAlignment)
                }
            }
            .frame(maxWidth: .infinity, alignment: line.isDuet ? .trailing : .leading)
            .opacity(rowOpacity)
            .blur(radius: rowBlur)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .smooth(duration: 0.34), value: isActive)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isBrowsing)
        .accessibilityLabel(line.text)
        .accessibilityHint("Нажмите, чтобы перемотать к этой строке")
    }

    @ViewBuilder
    private var lineTextView: some View {
        if isActive, let words = line.words, !words.isEmpty, !reduceMotion {
            let p = wordProgress
            Text(line.text)
                .foregroundStyle(Color.white.opacity(0.36))
                .overlay(alignment: .leading) {
                    Text(line.text)
                        .foregroundStyle(Color.white)
                        .mask(alignment: .leading) {
                            GeometryReader { geo in
                                LinearGradient(
                                    stops: [
                                        .init(color: .black, location: max(0, p - 0.08)),
                                        .init(color: .clear, location: min(1, p + 0.02))
                                    ],
                                    startPoint: .leading,
                                    endPoint: .trailing
                                )
                                .frame(width: geo.size.width)
                            }
                        }
                }
        } else {
            Text(line.text)
                .foregroundStyle(Color.white)
        }
    }
}

#Preview("Coda Style Mini Player") {
    ZStack {
        Color.black.ignoresSafeArea()
        CodaFloatingMiniPlayerBar(
            title: "Midnight City",
            subtitle: "M83 — Hurry Up, We're Dreaming",
            artworkImage: nil,
            isPlaying: true,
            isLiked: true,
            progressRatio: 0.42,
            onTapOpen: {},
            onTogglePlayPause: {},
            onNext: {},
            onToggleLike: {}
        )
    }
    .preferredColorScheme(.dark)
}
