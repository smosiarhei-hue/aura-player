import SwiftUI

struct SonivoHomeRedesignedView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var antigravity = AntigravityTransitionManager.shared
    @State private var player = ActivePlayerPresentation()
    @State private var ym = YandexMusicService.shared
    @State private var library = LibraryStore.shared
    @State private var chart: [YandexMusicService.YMTrackItem] = []
    @State private var newTracks: [YandexMusicService.YMTrackItem] = []
    @State private var isLoading = true
    @State private var loadError: String?
    @State private var waveHeroIsVisible = true
    @State private var waveTopInset: CGFloat = 0
    @State private var showSettings = false
    @State private var showPlayer = false
    @Namespace private var playerTransition
    @State private var showAIAssistant = false
    @State private var waveStore = WaveSettingsStore.shared
    @State private var themeManager = ThemeFontManager.shared
    @State private var showShakeOverlay = false
    @State private var shakeTriggerCount = 0
    @State private var shakeHUDMessage = "Волна встряхнута!"
    @State private var shakeHUDDetail = "Свежие треки с выбранными настройками"
    @State private var lastShakeTimestamp: TimeInterval = 0

    private var moodStation: YandexMusicService.StationOption { ym.waveMoodStation }
    private var waveColors: [Color] {
        let station = moodStation.gradient.compactMap(Color.init(hex:))
        let reference: [Color] = [
            Color(red: 1.0, green: 0.02, blue: 0.72),
            Color(red: 0.52, green: 0.08, blue: 1.0),
            Color(red: 1.0, green: 0.08, blue: 0.10),
            Color(red: 1.0, green: 0.55, blue: 0.03),
            Color(red: 0.10, green: 0.72, blue: 1.0)
        ]
        return station.isEmpty ? reference : Array((station + reference).prefix(5))
    }

    private var shakeWavePalette: [Color] {
        [themeManager.accentColor, themeManager.flameColor]
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                ZStack(alignment: .top) {
                    SN.bg.ignoresSafeArea()

                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 24) {
                            waveHero
                            quickDestinations
                            chartSection
                            newTracksSection
                        }
                        .padding(.bottom, 120)
                    }
                    .scrollClipDisabled() // The hero background may extend upward into the status area.
                    .refreshable { await load(force: true) }
                }
                .modifier(DistortionWaveLensHostModifier(isActive: showShakeOverlay))

                // Fullscreen Liquid Glass distortion wave triggered on phone shake.
                ShaderShakeOverlayView(
                    isActive: showShakeOverlay,
                    triggerCount: shakeTriggerCount,
                    palette: waveColors,
                    title: shakeHUDMessage,
                    subtitle: shakeHUDDetail,
                    onDismiss: {
                        showShakeOverlay = false
                    }
                )
            }
            .onGeometryChange(for: CGFloat.self) { geometry in
                geometry.safeAreaInsets.top
            } action: { waveTopInset=max(0,$0) }
            .navigationBarHidden(true)
            .sheet(isPresented: $showSettings) { SettingsView() }
            .fullScreenCover(isPresented: $showAIAssistant) { AIMusicAssistantView() }
            .fullScreenCover(isPresented: $showPlayer) {
                PlayerScreenV2(isPresented: $showPlayer).modifier(PlayerFullscreenPresentation(sourceID: "player.home", namespace: playerTransition))
            }
            .task { await player.observeTimeline() }
            .task { await load() }
            .onAppear { updateAntigravityLifecycle(isOnMain: true) }
            .onDisappear { updateAntigravityLifecycle(isOnMain: false) }
            .onChange(of: scenePhase) { _, _ in updateAntigravityLifecycle(isOnMain: true) }
            .onChange(of: showSettings) { _, _ in updateAntigravityLifecycle(isOnMain: true) }
            .onChange(of: showAIAssistant) { _, _ in updateAntigravityLifecycle(isOnMain: true) }
            .onChange(of: showPlayer) { _, _ in updateAntigravityLifecycle(isOnMain: true) }
            .onReceive(NotificationCenter.default.publisher(for: .deviceDidShakeNotification)) { _ in
                guard scenePhase == .active && !showPlayer && !showSettings && !showAIAssistant else { return }
                triggerShakeWave()
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.significantTimeChangeNotification)) { _ in
                Task { await load(force: true) }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)) { _ in
                if !ym.isDailyPremiereCacheValid {
                    Task { await load() }
                }
            }
        }
    }


    private var waveHero: some View {
        MyWaveHeroView(
            player: player,
            showPlayer: $showPlayer,
            showSettings: $showSettings,
            showAIAssistant: $showAIAssistant,
            onToggleWave: toggleWave,
            onShakeWave: { triggerShakeWave() }
        )
        .matchedTransitionSource(id: "player.home", in: playerTransition)
        // The ribbons dissolve into the inherited light/dark theme on every edge.
        .frame(maxWidth: .infinity)
        .background(alignment: .top) {
            GeometryReader { hero in
                ZStack {
                    SN.bg
                    MusicWaveBackground(
                        colors: player.displayTrack?.palette ?? waveColors,
                        track: player.displayTrack,
                        isPlaying: player.isPlaying,
                        isVisible: waveHeroIsVisible && !showPlayer && !showSettings && !showAIAssistant && !showShakeOverlay
                    )
                }
                .frame(width: hero.size.width,height: hero.size.height+waveTopInset)
                .clipped() // Clip the extended BACKGROUND, not the foreground hero.
                .offset(y: -waveTopInset) // Bottom stays at hero.size.height, unchanged.
            }
            .allowsHitTesting(false)
        }
        // Scrolls with this hero only; never becomes a global Popular/Charts background.
        .onScrollVisibilityChange(threshold: 0.01) { isVisible in
            waveHeroIsVisible = isVisible
        }
    }

    private var quickDestinations: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                // AI Музыкальный Куратор
                Button {
                    Haptics.tap(.medium)
                    showAIAssistant = true
                } label: {
                    quickCard(
                        "AI Куратор",
                        subtitle: "Плейлисты 2026",
                        icon: "wand.and.stars",
                        colors: [Color(hex: "#FF455B") ?? .pink, Color(hex: "#9333EA") ?? .purple]
                    )
                }
                .buttonStyle(TactileButtonStyle(scale: 0.96))

                // Пункт «Незнакомое» (быстрый переход в режим открытий и новых треков)
                Button {
                    Haptics.tap(.medium)
                    triggerShakeWave(forceDiscover: true)
                } label: {
                    quickCard(
                        "Незнакомое",
                        subtitle: "Новые открытия",
                        icon: "sparkles",
                        colors: [Color(red: 0.0, green: 0.95, blue: 0.99), Color(red: 0.31, green: 0.67, blue: 0.99)]
                    )
                }
                .buttonStyle(TactileButtonStyle(scale: 0.96))

                NavigationLink { LibraryView() } label: {
                    quickCard("Для вас", subtitle: "Персональная музыка", icon: "person.2.fill", colors: [waveColors[0], waveColors[2]])
                }
                NavigationLink { TrendsExploreView() } label: {
                    quickCard("Тренды", subtitle: "Сейчас слушают", icon: "chart.line.uptrend.xyaxis", colors: [waveColors[1], waveColors[4]])
                }
                NavigationLink { LibraryView() } label: {
                    quickCard("Мне нравится", subtitle: "Любимые треки", icon: "heart.fill", colors: [Color.red, waveColors[0]])
                }
            }
            .padding(.horizontal, 16)
        }
        .buttonStyle(.plain)
    }

    private func quickCard(_ title: String, subtitle: String, icon: String,
                           colors: [Color]) -> some View {
        HStack(spacing: 12) {
            ZStack {
                LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
                Image(systemName: icon).font(.system(size: 20, weight: .bold)).foregroundStyle(.white)
            }
            .frame(width: 48, height: 48).clipShape(Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(SN.text(.headline, .bold)).foregroundStyle(SN.ink)
                Text(subtitle).font(SN.text(.caption)).foregroundStyle(SN.inkMuted)
            }
        }
        .padding(14).frame(width: 245, alignment: .leading)
        .background(.ultraThinMaterial.opacity(0.60), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background(SN.card, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }

    private var moodSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            sectionTitle("Настроение", subtitle: "Измени характер своей волны")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(MoodPreset.allCases) { preset in
                        LiquidGlassMoodCapsule(preset: preset) {
                            Haptics.tap(.light)
                            MoodRadioEngine.shared.start(mood: preset)
                            showPlayer = true
                        }
                    }
                }.padding(.horizontal, 16)
            }
        }
    }

    private var chartSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            NavigationLink {
                Top100ChartView(title: "Чарт · Топ 100", tracks: chart)
            } label: {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Чарт").font(SN.display(.title2, .bold)).foregroundStyle(SN.ink)
                            AppleFlareIcon(name: "FlareChart", size: 26, glowColor: SN.amber)
                        }
                        Text("Главные треки сегодня").font(SN.text(.caption)).foregroundStyle(SN.inkMuted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(SN.inkMuted)
                        .frame(width: SN.tapTarget, height: SN.tapTarget)
                }
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(CardPressStyle(scale: 0.98, haptic: true))

            if isLoading && chart.isEmpty { SonivoLoadingState(title: "Обновляем чарт…") }
            else if let loadError, chart.isEmpty { SonivoErrorState(message: loadError) { Task { await load() } } }
            else {
                LazyVStack(spacing: 2) {
                    ForEach(Array(chart.prefix(6).enumerated()), id: \.element.id) { index, item in
                        SonivoCatalogTrackRow(item: item, rank: index + 1) { 
                            SonivoPlay.track(item, in: chart)
                            showPlayer = true
                        }
                    }
                }.padding(.horizontal, 16)
            }
        }
    }

    private var newTracksSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            NavigationLink {
                PremiereTracksView(tracks: newTracks, title: "Топ-100 премьер")
            } label: {
                HStack(alignment: .center) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 8) {
                            Text("Премьера")
                                .font(SN.display(.title2, .bold))
                                .foregroundStyle(SN.ink)
                            AppleFlareIcon(name: "FlarePremiere", size: 26, glowColor: SN.ember)
                            ApplePremiereBadge(title: "ТОП-100")
                        }
                        Text("Топ-100 премьер • Обновление в 00:00")
                            .font(SN.text(.caption))
                            .foregroundStyle(SN.inkMuted)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(SN.inkMuted)
                        .frame(width: SN.tapTarget, height: SN.tapTarget)
                }
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(CardPressStyle(scale: 0.98, haptic: true))

            LazyVStack(spacing: 2) {
                ForEach(Array(newTracks.prefix(5).enumerated()), id: \.element.id) { index, item in
                    SonivoCatalogTrackRow(item: item, rank: index + 1) {
                        SonivoPlay.track(item, in: newTracks)
                        showPlayer = true
                    }
                }
            }
            .padding(.horizontal, 16)

            if !newTracks.isEmpty {
                NavigationLink {
                    PremiereTracksView(tracks: newTracks, title: "Топ-100 премьер")
                } label: {
                    HStack(spacing: 8) {
                        Text("Смотреть все 100 премьер")
                            .font(SN.text(.subheadline, .bold))
                            .foregroundStyle(SN.ink)
                        Spacer()
                        Image(systemName: "arrow.right")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(SN.inkMuted)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(.ultraThinMaterial.opacity(0.60), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .background(SN.card, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .buttonStyle(GlassPressStyle())
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
        }
    }

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(SN.display(.title2, .bold)).foregroundStyle(SN.ink)
            Text(subtitle).font(SN.text(.caption)).foregroundStyle(SN.inkMuted)
        }.padding(.horizontal, 16)
    }

    private func toggleWave() {
        Haptics.tap(.medium)
        let sameStation = ym.activeStationId == moodStation.stationId
        if sameStation && player.isPlaying {
            player.pause()
        } else {
            if sameStation, ym.waveError != nil { player.next() }
            else { SonivoPlay.wave(moodStation) }
            showPlayer = true
        }
    }

    /// Встряхивание обновляет поток без сброса выбранного характера, языка и настроения.
    private func triggerShakeWave(forceDiscover: Bool = false) {
        guard scenePhase == .active && !showPlayer && !showSettings && !showAIAssistant,
              antigravity.phase == .idle, !showShakeOverlay else { return }

        let now = Date().timeIntervalSince1970
        guard now - lastShakeTimestamp > ShaderImpulseTimeline.duration else { return }
        lastShakeTimestamp = now

        // Queue refresh only; visual feedback is owned by the shader overlay.
        antigravity.triggerShift(forceDiscover: forceDiscover)

        // Start one shader timeline shared with CoreHaptics.
        shakeTriggerCount += 1
        showShakeOverlay = true

        // The explicit discovery card changes mode; an ordinary shake preserves settings.
        shakeHUDMessage = forceDiscover ? "Новый поток" : "Поток обновлён!"
        let diversity = forceDiscover ? WaveDiversity.discover : waveStore.diversity
        shakeHUDDetail = "\(diversity.title) • \(waveStore.language.title) • \(waveStore.moodEnergy.title)"

    }

    // Proximity sensor disabled per user request: proximityState remains false so phone calls mode is never triggered
    private var proximityState: Bool { false }

    private func updateAntigravityLifecycle(isOnMain: Bool = true) {
        antigravity.updateLifecycle(
            isAppActive: scenePhase == .active,
            isModalActive: showSettings || showPlayer || showAIAssistant,
            isOnMainScreen: isOnMain
        )
    }

    private func load(force: Bool = false) async {
        isLoading = true; loadError = nil
        do { chart = try await ym.getChart(force: force) }
        catch { chart = []; loadError = "Не удалось обновить чарт. Проверь подключение к Яндекс Музыке." }
        newTracks = await ym.getNewTracks(limit: 100, force: force)
        isLoading = false
    }
}
