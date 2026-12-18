import SwiftUI
import UIKit

@main
struct SonivoApp: App {
    @Environment(\.scenePhase) private var scenePhase
    init() {
        // Smooth ProMotion deceleration (120/220Hz feel) — long buttery kinetic coasting
        UIScrollView.appearance().decelerationRate = UIScrollView.DecelerationRate.normal
        UIScrollView.appearance().bounces = true
    }
    var body: some Scene {
        WindowGroup { SonivoLaunchHost() }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { PlayerCore.shared.savePlaybackState() }
                guard phase == .background else { return }
                let lease = UIApplication.shared.beginBackgroundTask(withName: "Library metadata save", expirationHandler: nil)
                Task { @MainActor in
                    await LibraryPersistenceWriter.shared.flush()
                    if lease != .invalid { UIApplication.shared.endBackgroundTask(lease) }
                }
            }
    }
}

enum AppTab: String, CaseIterable, Identifiable {
    case home = "Home", browse = "Browse", radio = "Radio", library = "Library", search = "Search"
    var id: String { rawValue }
    var label: String {
        switch self {
        case .home: "Главная"
        case .browse: "Новое"
        case .radio: "Радио"
        case .library: "Медиатека"
        case .search: "Поиск"
        }
    }
    var icon: String {
        switch self {
        case .home: "house.fill"
        case .browse: "square.grid.2x2.fill"
        case .radio: "dot.radiowaves.left.and.right"
        case .library: "square.stack.fill"
        case .search: "magnifyingglass"
        }
    }
}

struct RootView: View {
    @AppStorage(MusicCatalogSource.storageKey) private var catalogSourceRaw = MusicCatalogSource.yandex.rawValue
    var onExternalPlaybackOpen: (() -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @State private var player = PlayerCore.shared
    @State private var router = PlaybackCommandRouter.shared
    @State private var themeManager = ThemeFontManager.shared
    @State private var tab: AppTab = .home
    @State private var ym = YandexMusicService.shared
    @State private var rootSheet: RootSheet?
    private enum RootSheet: String, Identifiable {
        case account, settings
        var id: String { rawValue }
    }
    @State private var showPlayer = false
    @Namespace private var playerTransition
    static let playerZoomID = "now-playing-artwork"
    private var v2OwnsPlayback: Bool { false }
    private var neuroOwnsPlayback: Bool { false }
    private var presentedTrack: Track? {
        player.currentTrack
    }
    private var presentedIsPlaying: Bool {
        player.isPlaying
    }
    private var miniVisible: Bool {
        guard let track = presentedTrack else { return false }
        return !track.title.isEmpty || track.isStream || track.duration > 0
    }
    var body: some View {
        TabView(selection: $tab) {
            Tab(AppTab.home.label, systemImage: AppTab.home.icon, value: .home) {
                if ym.isUserLoggedIn { SonivoHomeRedesignedView() }
                else { SonivoLocalHomeView(onConnect: { rootSheet = .account }, onSettings: { rootSheet = .settings }) }
            }
            if ym.isUserLoggedIn {
                Tab(AppTab.browse.label, systemImage: AppTab.browse.icon, value: .browse) { TrendsExploreView() }
                Tab(AppTab.radio.label, systemImage: AppTab.radio.icon, value: .radio) { RadioStationsExploreView() }
            }
            Tab(AppTab.library.label, systemImage: AppTab.library.icon, value: .library) { LibraryView() }
            Tab(AppTab.search.label, systemImage: AppTab.search.icon, value: .search, role: .search) {
                if MusicCatalogSource.resolve(catalogSourceRaw) == .spotifyCatalog {
                    SpotifyCatalogSearchView(isActive: tab == .search)
                } else {
                    if ym.isUserLoggedIn { SearchCatalogView(isActive: tab == .search) } else { SonivoLocalSearchView(isActive: tab == .search) }
                }
            }
        }
        .modifier(SonivoLiveActivityLifecycle())
        .accessibilityIdentifier("sonivo.root.tabs")
        .tint(themeManager.accentColor)
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            if miniVisible { NativeMiniPlayer(showPlayer: $showPlayer, zoomNamespace: playerTransition) }
        }
        .sheet(item: $rootSheet) { sheet in
            switch sheet {
            case .account: YandexAuthSheet(onLoggedIn: { tab = .home })
            case .settings: SettingsView()
            }
        }
        .onChange(of: ym.isRestoringInitialAccount) { _, restoring in
            if !restoring { player.restorePlaybackState() }
        }
        .onChange(of: ym.isUserLoggedIn) { _, loggedIn in
            if loggedIn { player.restorePlaybackState() }
            if !loggedIn {
                if tab == .browse || tab == .radio { tab = .home }
                restrictGuestPlayback()
            }
        }
        .fullScreenCover(isPresented: $showPlayer) {
            PlayerScreenV2(isPresented: $showPlayer)
                .modifier(PlayerFullscreenPresentation(sourceID: Self.playerZoomID, namespace: playerTransition))
        }
        .onAppear {
            PlaybackAudioSessionCoordinator.shared.install()
            player.restorePlaybackState()
            if !ym.isUserLoggedIn && !ym.isRestoringInitialAccount { restrictGuestPlayback() }
            let active = (scenePhase == .active)
            player.setApplicationSceneActive(active)
            AutoMixV2NowPlayingCenter.shared.setApplicationSceneActive(active)
            AutoMixV2NowPlayingCenter.shared.setFullPlayerVisible(showPlayer)
        }
        .onChange(of: showPlayer) { _, visible in
            AutoMixV2NowPlayingCenter.shared.setFullPlayerVisible(visible)
        }
        .onChange(of: scenePhase) { _, phase in
            let active = (phase == .active)
            player.setApplicationSceneActive(active)
            AutoMixV2NowPlayingCenter.shared.setApplicationSceneActive(active)
            AutoMixV2NowPlayingCenter.shared.setFullPlayerVisible(showPlayer)
        }
        .onOpenURL { url in
            guard SonivoExternalPlaybackRoute.accepts(url) else { return }
            onExternalPlaybackOpen?(); showPlayer = true
        }
        .onContinueUserActivity("com.apple.mediaitem") { activity in
            guard PlaybackAudioSessionCoordinator.shared.allowsSystemPlaybackPublication() else { return }
            let ownURL = activity.webpageURL.map(SonivoExternalPlaybackRoute.accepts) ?? false
            let ownTrack = player.currentTrack.map { activity.targetContentIdentifier == $0.id.uuidString } ?? false
            guard ownURL || ownTrack else { return }
            onExternalPlaybackOpen?(); showPlayer = true
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing { PlaybackAudioSessionCoordinator.shared.activateForPlayback() }
        }
    }
    private func restrictGuestPlayback() {
        if player.currentTrack?.isStream == true { player.stopAndClear() }
        player.queue.removeAll { $0.isStream }
    }


}

struct NativeMiniPlayer: View {
    @State private var player = ActivePlayerPresentation()
    @State private var library = LibraryStore.shared
    @State private var themeManager = ThemeFontManager.shared
    @Binding var showPlayer: Bool
    let zoomNamespace: Namespace.ID
    @ScaledMetric(relativeTo: .body) private var controlSide: CGFloat = 44
    private var tapSide: CGFloat { max(44, min(controlSide, 56)) }
    private var track: Track? { player.displayTrack }
    private var isPlaying: Bool { player.isPlaying }
    @State private var showsWaitingStatus = false
    private var isWaitingForAudio: Bool { player.isLoading || player.isBuffering }
    private var playbackFraction: Double {
        guard player.duration > 0 else { return 0 }
        return min(1, max(0, player.progress / player.duration))
    }
    private var statusText: String {
        if showsWaitingStatus && isWaitingForAudio {
            return player.isBuffering ? "Буферизация…" : "Подключение…"
        }
        return track?.artist ?? ""
    }
    var body: some View {
        VStack(spacing: 3) {
            HStack(spacing: 8) {
                Button(action: open) {
                    HStack(spacing: 10) {
                        MiniPlayerArtwork(track: track)
                            .matchedTransitionSource(id: RootView.playerZoomID, in: zoomNamespace)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(track?.title ?? "")
                                    .font(.system(size: 13.5, weight: .semibold))
                                    .foregroundStyle(SN.ink)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                if player.isTransitionActive {
                                    HStack(spacing: 3) {
                                        Circle()
                                            .fill(themeManager.accentColor)
                                            .frame(width: 5, height: 5)
                                        Text("Mix")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(themeManager.accentColor)
                                    }
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.white.opacity(0.10), in: Capsule())
                                    .overlay(
                                        Capsule().stroke(Color.white.opacity(0.15), lineWidth: 0.75)
                                    )
                                }
                            }
                            Text(statusText)
                                .font(.system(size: 11.5))
                                .foregroundStyle((showsWaitingStatus && isWaitingForAudio) ? SN.amber : SN.inkMuted)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(CardPressStyle(scale: 0.98, haptic: true))
                .accessibilityLabel(track.map { "Открыть плеер: \($0.title)" } ?? "Открыть плеер")

                HStack(spacing: 2) {
                    if let track {
                        let isFav = library.isTrackFavorite(track)
                        Button { toggleFavorite(track) } label: {
                            Image(systemName: isFav ? "heart.fill" : "heart")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(isFav ? Color(red: 1.0, green: 0.216, blue: 0.373) : SN.inkMuted)
                                .frame(width: 34, height: tapSide)
                                .contentShape(Circle())
                        }
                        .buttonStyle(TactileButtonStyle(scale: 0.90))
                        .accessibilityLabel(isFav ? "Убрать из избранного" : "Добавить в избранное")
                    }

                    Button(action: togglePlayback) {
                        ZStack {
                            Circle()
                                .fill(
                                    LinearGradient(
                                        colors: [
                                            Color(red: 0.973, green: 0.980, blue: 0.988),
                                            Color(red: 0.894, green: 0.918, blue: 0.957)
                                        ],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                                .frame(width: 34, height: 34)
                                .shadow(color: Color.white.opacity(0.16), radius: 6, y: 2)
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Color(red: 0.047, green: 0.055, blue: 0.078))
                                .offset(x: isPlaying ? 0 : 1)
                                .contentTransition(.symbolEffect(.replace))
                        }
                        .frame(width: tapSide, height: tapSide)
                        .contentShape(Circle())
                    }
                    .buttonStyle(TactileButtonStyle(scale: 0.92))
                    .accessibilityLabel(isPlaying ? "Пауза" : "Воспроизвести")

                    Button(action: nextTrack) {
                        Image(systemName: "forward.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(SN.ink.opacity(0.92))
                            .frame(width: 38, height: tapSide)
                            .contentShape(Circle())
                    }
                    .buttonStyle(TactileButtonStyle(scale: 0.92))
                    .accessibilityLabel("Следующий трек")
                }
            }
            ProgressView(value: playbackFraction)
                .progressViewStyle(.linear)
                .tint(themeManager.accentColor)
                .scaleEffect(x: 1, y: 0.55)
        }
        .task(id: isWaitingForAudio) {
            showsWaitingStatus = false
            guard isWaitingForAudio else { return }
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard !Task.isCancelled, isWaitingForAudio else { return }
            showsWaitingStatus = true
        }
        .frame(maxWidth: .infinity).padding(.leading, 14).padding(.trailing, 6).padding(.vertical, 4)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1).contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 10).onEnded { if $0.translation.height < -20 { open() } })
        .task { await player.observeTimeline() }
    }
    private func open() { Haptics.tap(.light); showPlayer = true }
    private func toggleFavorite(_ track: Track) { Haptics.tap(.light); library.toggleFavorite(track) }
    private func togglePlayback() { Haptics.tap(.medium); PlaybackAudioSessionCoordinator.shared.activateForPlayback(); player.togglePlay() }
    private func nextTrack() { Haptics.tap(.light); PlaybackAudioSessionCoordinator.shared.activateForPlayback(); player.next() }
}

/// Windows Sonivo pearlescent 44pt rounded artwork with prismatic edge rim.
struct MiniPlayerArtwork: View {
    let track: Track?
    private let side: CGFloat = 44

    var body: some View {
        Group {
            if let track, let image = LibraryStore.cachedArtworkImage(for: track) {
                fittedArtwork(Image(uiImage: image))
            } else if let cover = track?.coverURL, let url = URL(string: cover) {
                AsyncImage(url: url) { phase in
                    if case .success(let image) = phase {
                        fittedArtwork(image)
                    } else {
                        placeholder
                    }
                }
                .id(track?.id)
            } else {
                placeholder
            }
        }
        .frame(width: side, height: side)
        .background(Color.white.opacity(0.06))
        .overlay {
            LinearGradient(
                stops: [
                    .init(color: Color.white.opacity(0.16), location: 0.0),
                    .init(color: Color(red: 0.51, green: 0.78, blue: 1.0).opacity(0.06), location: 0.28),
                    .init(color: Color.clear, location: 0.56),
                    .init(color: Color(red: 1.0, green: 0.77, blue: 0.92).opacity(0.05), location: 1.0)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .opacity(0.42)
            .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(
                    LinearGradient(
                        stops: [
                            .init(color: Color.white.opacity(0.34), location: 0.0),
                            .init(color: Color(red: 0.47, green: 0.82, blue: 1.0).opacity(0.22), location: 0.38),
                            .init(color: Color.white.opacity(0.08), location: 0.68),
                            .init(color: Color(red: 1.0, green: 0.65, blue: 0.86).opacity(0.22), location: 1.0)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    ),
                    lineWidth: 1
                )
                .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
        .fixedSize()
        .accessibilityHidden(true)
    }

    private func fittedArtwork(_ image: Image) -> some View {
        image.resizable()
            .scaledToFill()
            .frame(width: side, height: side)
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(colors: track?.palette ?? [SN.accent, SN.flame],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
            Image(systemName: "music.note")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
        }
        .frame(width: side, height: side)
    }
}

// MARK: - Системный жест встряхивания устройства (Shake to Wave)

extension NSNotification.Name {
    static let deviceDidShakeNotification = NSNotification.Name("sonivo.deviceDidShakeNotification")
}

extension UIWindow {
    open override func motionEnded(_ motion: UIEvent.EventSubtype, with event: UIEvent?) {
        super.motionEnded(motion, with: event)
        if motion == .motionShake {
            NotificationCenter.default.post(name: .deviceDidShakeNotification, object: event)
        }
    }
}
