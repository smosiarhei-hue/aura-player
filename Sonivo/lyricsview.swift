import SwiftUI
import AVFoundation

// MARK: - Synchronized lyrics using source timestamps

struct LyricsView: View {
    let lyrics: Lyrics?
    let isLoading: Bool
    var player: ActivePlayerPresentation = .shared
    @AppStorage("sonivo_use_coda_player_design") private var useCodaPlayerDesign = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showAddCustomLyrics = false
    @State private var amllFailed = false
    @State private var spectrum = SpectrumAnalyzer.shared

    var body: some View {
        Group {
                if isLoading {
                    SonivoLoadingState(title: "Загрузка текста…")
                } else if let lyrics, !lyrics.lines.isEmpty {
                    if let currentTrack = player.displayTrack,
                       let lyricsTitle = lyrics.title,
                       !currentTrack.title.isEmpty,
                       !lyricsTitle.isEmpty,
                       LyricsMatchPolicy.knownArtist(currentTrack.artist),
                       !LyricsMatchPolicy.matches(title: currentTrack.title, artist: currentTrack.artist,
                           candidateTitle: lyricsTitle, candidateArtist: lyrics.artist) {
                        // Title mismatch guard during track transition
                        SonivoLoadingState(title: "Загрузка текста…")
                    } else if useCodaPlayerDesign && lyrics.isSynchronized && !UIAccessibility.isVoiceOverRunning {
                        ZStack(alignment: .topTrailing) {
                            CodaAppleMusicLyricsView(
                                lyrics: lyrics,
                                currentTime: LyricsPlaybackClock.time(for: player),
                                isPlaying: player.isPlaying,
                                bottomPadding: 56,
                                onSeek: { targetTime in
                                    Haptics.tap(.light)
                                    player.seek(to: LyricsPlaybackClock.seekTime(lineStart: targetTime))
                                }
                            )
                            .ignoresSafeArea(edges: .bottom)

                            Button {
                                Haptics.tap(.light)
                                showAddCustomLyrics = true
                            } label: {
                                Label("Изменить текст", systemImage: "square.and.pencil")
                                    .font(SN.text(.caption, .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .padding(.top, 10)
                            .padding(.trailing, 16)
                        }
                    } else if lyrics.isSynchronized && !UIAccessibility.isVoiceOverRunning && !reduceMotion && !amllFailed {
                        ZStack(alignment: .topTrailing) {
                            AMLLLyricsView(
                                lyrics: lyrics,
                                player: player,
                                failed: $amllFailed,
                                artworkImage: player.displayTrack.flatMap { LibraryStore.cachedArtworkImage(for: $0) },
                                bassEnergy: player.isPlaying ? CGFloat(min(1, max(0, spectrum.dynamicBass))) : 0,
                                showsMeshBackground: false,
                                bottomPadding: 56
                            )
                            .ignoresSafeArea(edges: .bottom)

                            Button {
                                Haptics.tap(.light)
                                showAddCustomLyrics = true
                            } label: {
                                Label("Изменить текст", systemImage: "square.and.pencil")
                                    .font(SN.text(.caption, .semibold))
                                    .foregroundStyle(.white.opacity(0.88))
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .background(.ultraThinMaterial, in: Capsule())
                            }
                            .padding(.top, 10)
                            .padding(.trailing, 16)
                        }
                    } else {
                        TypographyLyricsView(lyrics: lyrics, player: player,
                            onEditLyrics: { showAddCustomLyrics = true })
                    }
                } else {
                    EmptyLyricsState(player: player, onAddLyrics: { showAddCustomLyrics = true })
                }
        }
        .onChange(of: lyrics?.lines.first?.id) { _, _ in amllFailed = false }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: $showAddCustomLyrics) {
            if let track = player.displayTrack {
                AddCustomLyricsSheet(track: track)
            }
        }
        .background {
            if useCodaPlayerDesign {
                let artwork = player.displayTrack.flatMap { LibraryStore.memoryCachedArtworkImage(for: $0) }
                let palette = player.displayTrack?.palette ?? []
                CodaFluidArtworkBackdrop(
                    artworkImage: artwork,
                    paletteColors: palette,
                    isPlaying: player.isPlaying,
                    energy: player.isPlaying ? Double(min(1, max(0, spectrum.dynamicLevel))) : 0,
                    darkOverlayOpacity: 0.40
                )
            } else {
                GeometryReader { geo in
                    ZStack {
                        Color(red: 0.047, green: 0.051, blue: 0.071)
                        RadialGradient(colors: [SN.accent.opacity(0.16), .clear],
                            center: .trailing, startRadius: 0, endRadius: 550)
                        if let track = player.displayTrack {
                            Group {
                                if let artwork = LibraryStore.memoryCachedArtworkImage(for: track) {
                                    Image(uiImage: artwork)
                                        .resizable().scaledToFill()
                                } else if let raw = track.coverURL, let url = URL(string: raw) {
                                    AsyncImage(url: url) { phase in
                                        if let image = phase.image {
                                            image.resizable().scaledToFill()
                                        } else {
                                            Color.clear
                                        }
                                    }
                                }
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped().scaleEffect(1.20).blur(radius: 36)
                        }
                        Color.black.opacity(0.46)
                    }
                }
                .ignoresSafeArea()
            }
        }
        .preferredColorScheme(.dark)
        .task { await player.observeTimeline() }
    }
}

// MARK: - RichSync / Enhanced LRC word starts

/// Connects genuine source word timings to the existing 120 Hz kinetic lyric renderer.
/// Line-only lyrics continue through SyncedLyrics unchanged.
private struct DynamicWordLyrics: View {
    let lyrics: Lyrics
    let player: ActivePlayerPresentation
    @State private var settings = SettingsStore.shared

    private var playbackTime: TimeInterval {
        LyricsPlaybackClock.time(for: player)
    }

    var body: some View {
        KineticLyricsView(
            phrases: LyricPhrase.from(lines: lyrics.lines),
            currentTime: .constant(playbackTime),
            isPlaying: player.isPlaying,
            fontSize: max(30, settings.lyricsFontSize * 0.82),
            sampleTime: { LyricsPlaybackClock.time(for: player) }
        )
        .padding(.horizontal, 24)
        .padding(.top, 56)
        .padding(.bottom, 108)
        .task { await player.observeTimeline() }
    }
}

// MARK: - Synchronized Scrolling Lyrics (Auto-centered, Smooth Glide Scrolling)

private struct SyncedLyrics: View {
    let lyrics: Lyrics
    let player: ActivePlayerPresentation
    var onEditLyrics: (() -> Void)? = nil
    @State private var settings = SettingsStore.shared
    @State private var isUserInteracting = false
    @State private var interactionResetTask: Task<Void, Never>? = nil
    @State private var frameClock = LyricsDisplayClock()
    private var activeIndex: Int? { frameClock.activeIndex }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: 28) {
                    ForEach(Array(lyrics.lines.enumerated()), id: \.element.id) { idx, line in
                        Button {
                            Haptics.tap(.medium)
                            interactionResetTask?.cancel()
                            isUserInteracting = false
                            if lyrics.isSynchronized {
                                player.seek(to: LyricsPlaybackClock.seekTime(lineStart: line.startTime))
                                if !player.isPlaying {
                                    player.resume()
                                }
                            }
                            withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) {
                                proxy.scrollTo(idx, anchor: .center)
                            }
                        } label: {
                            LyricsLineView(
                                line: line,
                                isActive: idx == activeIndex
                            )
                        }
                        .buttonStyle(LyricsLineButtonStyle())
                        .accessibilityLabel(line.text)
                        .accessibilityHint("Перемотать к этой строке")
                        .id(idx)
                    }

                    // Source badge placed directly at the end of the text
                    if !lyrics.sourceName.isEmpty {
                        VStack(spacing: 8) {
                            HStack(spacing: 6) {
                                Image(systemName: "music.note")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("Источник: \(lyrics.sourceName)")
                                    .font(.system(size: 12, weight: .medium, design: .default))
                            }
                            .foregroundStyle(.white.opacity(0.45))

                            if let onEditLyrics {
                                Button {
                                    onEditLyrics()
                                } label: {
                                    HStack(spacing: 4) {
                                        Image(systemName: "pencil")
                                        Text("Изменить текст")
                                    }
                                    .font(SN.text(.caption2, .semibold))
                                    .foregroundStyle(.white.opacity(0.7))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .glassCapsule(interactive: true)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.top, 24)
                        .padding(.bottom, 40)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 240)
                .frame(maxWidth: .infinity)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 4)
                    .onChanged { _ in
                        if !isUserInteracting {
                            isUserInteracting = true
                        }
                        interactionResetTask?.cancel()
                        interactionResetTask = Task {
                            try? await Task.sleep(nanoseconds: 4_000_000_000)
                            if !Task.isCancelled {
                                await MainActor.run {
                                    isUserInteracting = false
                                }
                            }
                        }
                    }
            )
            .compositingGroup()
            .mask(
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0.0),
                        .init(color: .black, location: 0.10),
                        .init(color: .black, location: 0.88),
                        .init(color: .clear, location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
            .overlay(alignment: .bottomTrailing) {
                if isUserInteracting, let activeIndex {
                    Button {
                        Haptics.tap(.light)
                        interactionResetTask?.cancel()
                        isUserInteracting = false
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.88)) {
                            proxy.scrollTo(activeIndex, anchor: .center)
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 11, weight: .bold))
                            Text("К текущей")
                                .font(.system(size: 12, weight: .bold))
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.70), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.30), lineWidth: 0.5))
                        .shadow(color: Color.black.opacity(0.4), radius: 6, y: 2)
                    }
                    .buttonStyle(TactileButtonStyle(scale: 0.95))
                    .padding(.trailing, 20)
                    .padding(.bottom, 24)
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
            }
            .onChange(of: activeIndex) { _, index in
                if let index, !isUserInteracting {
                    LyricsFocusMotion.scroll(reduceMotion: reduceMotion) {
                        proxy.scrollTo(index, anchor: .center)
                    }
                }
            }
            .onAppear {
                if let activeIndex { proxy.scrollTo(activeIndex, anchor: .center) }
            }
        }
        .background { LyricsClockSurface(clock: frameClock, player: player, lyrics: lyrics) }
    }
}

// MARK: - Single Line (Large Bold Centered Typography — Matching Reference)

private struct LyricsLineView: View {
    let line: LyricsLine
    let isActive: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Text(line.text)
            .font(KaraokeTypography.font(size: 32))
            .foregroundStyle(isActive ? Color.white : Color.white.opacity(0.35))
            .blur(radius: (reduceMotion || isActive) ? 0 : 0.6)
            .scaleEffect(reduceMotion ? 1.0 : (isActive ? 1.03 : 1.0), anchor: .center)
            .shadow(color: isActive ? Color.black.opacity(0.40) : Color.clear, radius: 4, y: 1.5)
            .multilineTextAlignment(.center)
            .lineLimit(nil)
            .fixedSize(horizontal: false, vertical: true)
            .minimumScaleFactor(0.80)
            .lineSpacing(6)
            .frame(maxWidth: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .transaction { $0.animation = nil }
    }
}

private struct LyricsLineButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.70 : 1.0)
            .scaleEffect(configuration.isPressed ? 0.98 : 1.0)
            .animation(SN.fastSpring, value: configuration.isPressed)
    }
}

// MARK: - Static (unsynced) Lyrics List

private struct StaticLyricsList: View {
    let lyrics: Lyrics
    var onEditLyrics: (() -> Void)? = nil
    @State private var settings = SettingsStore.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .center, spacing: 22) {
                if let title = lyrics.title, !title.isEmpty {
                    Text(title)
                        .font(SN.display(.title2, .heavy))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    if let artist = lyrics.artist, !artist.isEmpty {
                        Text(artist)
                            .font(SN.text(.callout, .semibold))
                            .foregroundStyle(.white.opacity(0.70))
                            .multilineTextAlignment(.center)
                    }
                    Divider().overlay(Color.white.opacity(0.2)).padding(.vertical, 6)
                }
                ForEach(lyrics.lines) { line in
                    Text(line.text)
                        .font(KaraokeTypography.font(size: 26))
                        .foregroundStyle(Color.white.opacity(0.88))
                        .multilineTextAlignment(.center)
                        .lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .center)
                }
                if !lyrics.sourceName.isEmpty {
                    VStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "music.note")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Источник: \(lyrics.sourceName)")
                                .font(.system(size: 13, weight: .medium, design: .default))
                        }
                        .foregroundStyle(.white.opacity(0.55))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial.opacity(0.40), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5))

                        if let onEditLyrics {
                            Button {
                                onEditLyrics()
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "pencil.and.list.clipboard")
                                    Text("Синхронизировать или изменить")
                                }
                                .font(SN.text(.caption, .semibold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .glassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                            .padding(.top, 4)
                        }
                    }
                    .padding(.top, 24)
                }
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 80)
            .frame(maxWidth: .infinity, alignment: .center)
        }
    }
}

// MARK: - Empty / Not Found State

private struct EmptyLyricsState: View {
    var player: ActivePlayerPresentation = .shared
    var onAddLyrics: (() -> Void)? = nil
    @State private var settings = SettingsStore.shared

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "quote.bubble")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(Color.white.opacity(0.35))

            Text("Текст песни не найден")
                .font(SN.display(.headline, .bold))
                .foregroundStyle(.white)

            if let staticText = player.displayTrack?.lyricsText, !staticText.isEmpty {
                ScrollView {
                    Text(staticText)
                        .font(SN.text(.subheadline))
                        .foregroundStyle(Color.white.opacity(0.75))
                        .multilineTextAlignment(.center)
                        .lineSpacing(6)
                        .padding(.horizontal, 28)
                }
            } else {
                Text("Для этого трека пока нет текста песни.")
                    .font(SN.text(.footnote))
                    .foregroundStyle(Color.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            if let onAddLyrics {
                Button {
                    Haptics.tap(.light)
                    onAddLyrics()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "plus.circle.fill")
                        Text("Добавить текст песни")
                    }
                    .font(SN.text(.subheadline, .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 11)
                    .glassCapsule(interactive: true)
                }
                .buttonStyle(.plain)
                .padding(.top, 8)
            }
        }
        .padding(28)
    }
}

// MARK: - Add / Edit Custom Lyrics Sheet

struct AddCustomLyricsSheet: View {
    @Environment(\.dismiss) private var dismiss
    let track: Track

    @State private var lyricsInput: String = ""
    @State private var isDynamic: Bool = true
    @State private var hasExistingCustomLyrics: Bool = false

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 16) {
                    // Track header info
                    VStack(spacing: 4) {
                        Text(track.title)
                            .font(SN.rounded(.headline, .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)

                        Text(track.artist)
                            .font(SN.text(.subheadline))
                            .foregroundStyle(.white.opacity(0.65))
                            .lineLimit(1)
                    }
                    .padding(.top, 8)

                    // Mode picker
                    Picker("Тип текста", selection: $isDynamic) {
                        Text("Динамический (Караоке)").tag(true)
                        Text("Обычный текст").tag(false)
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal, 20)

                    if isDynamic {
                        Text("Для караоке нужны настоящие LRC или TTML-таймкоды. Без них текст останется обычным — авторазметка по длительности отключена.")
                            .font(SN.text(.caption2))
                            .foregroundStyle(.white.opacity(0.55))
                            .padding(.horizontal, 22)
                    }

                    // Text Editor
                    ZStack(alignment: .topLeading) {
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.white.opacity(0.06))
                            .overlay(
                                RoundedRectangle(cornerRadius: 16, style: .continuous)
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                            )

                        if lyricsInput.isEmpty {
                            Text(isDynamic
                                ? "Вставьте LRC или Apple Music / AMLL TTML (<tt ...>) с таймкодами:\n[00:12.30] Первая строка...\n[00:15.80] Вторая строка..."
                                : "Вставьте или введите текст песни построчно...")
                                .font(SN.text(.body))
                                .foregroundStyle(.white.opacity(0.35))
                                .padding(16)
                        }

                        TextEditor(text: $lyricsInput)
                            .font(SN.text(.body))
                            .foregroundStyle(.white)
                            .scrollContentBackground(.hidden)
                            .padding(12)
                    }
                    .padding(.horizontal, 20)

                    // Bottom action buttons
                    HStack(spacing: 12) {
                        if hasExistingCustomLyrics {
                            Button(role: .destructive) {
                                Haptics.tap(.medium)
                                LyricsService.shared.removeCustomLyrics(for: track)
                                dismiss()
                            } label: {
                                Text("Удалить свой текст")
                                    .font(SN.text(.subheadline, .semibold))
                                    .foregroundStyle(.red)
                                    .padding(.vertical, 12)
                                    .frame(maxWidth: .infinity)
                                    .glassCapsule(interactive: true)
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            saveLyrics()
                        } label: {
                            Text("Сохранить")
                                .font(SN.text(.subheadline, .bold))
                                .foregroundStyle(.white)
                                .padding(.vertical, 12)
                                .frame(maxWidth: .infinity)
                                .glassProminent(SN.amber)
                        }
                        .buttonStyle(.plain)
                        .disabled(lyricsInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                }
            }
            .navigationTitle("Редактор текста")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Отмена") { dismiss() }
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .onAppear {
                loadExisting()
            }
        }
    }

    private func loadExisting() {
        let key = "custom_lyrics_\(track.id.uuidString)"
        if let saved = UserDefaults.standard.string(forKey: key), !saved.isEmpty {
            lyricsInput = saved
            hasExistingCustomLyrics = true
            isDynamic = UserDefaults.standard.bool(forKey: "custom_lyrics_dynamic_\(track.id.uuidString)") || saved.contains("[")
        }
    }

    private func saveLyrics() {
        let trimmed = lyricsInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        Haptics.tap(.heavy)
        LyricsService.shared.saveCustomLyrics(text: trimmed, isDynamic: isDynamic, for: track)
        dismiss()
    }
}

