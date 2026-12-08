import SwiftUI

/// 音源优选: the platform's own tiers beside every custom source's answers
/// for the song that is playing. Picking one moves playback there at the
/// current position; the best is marked, and can be applied automatically.
struct PlaybackSourcePicker: View {
    let track: Track
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @StateObject private var search: DownloadSourceSearch
    @State private var official: [AudioQualityOption] = []
    @State private var officialState = OfficialState.loading
    @Environment(\.dismiss) private var dismiss

    private enum OfficialState: Equatable { case loading, loaded, failed(String) }

    private enum Best: Equatable {
        case official(AudioQuality)
        case custom(CustomSourcePin, AudioQuality)
    }

    init(track: Track) {
        self.track = track
        _search = StateObject(wrappedValue: DownloadSourceSearch(track: track))
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(track.name).font(.headline).lineLimit(2)
                        Text(currentDescription).font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                    }
                    .sourceGlassCard()
                    VStack(alignment: .leading, spacing: 12) {
                        Text("自动优选").font(Theme.Typography.cardTitle)
                        Toggle("播放时自动优选", isOn: $settings.autoPreferSource)
                            .tint(Theme.accent)
                        Button { if let best { apply(best) } } label: {
                            SourceOptionLabel(title: String(localized: "切换到最佳音源"), detail: bestDescription,
                                              isLoading: isComparing, isAvailable: best != nil && !isPlaying(best))
                        }
                        .buttonStyle(.plain)
                        .disabled(best == nil || isComparing || isPlaying(best))
                        Text("开启后，每首歌开始播放时比对官方音源与自定义音源，自定义音源能提供更高音质时自动切换；已下载的歌曲不受影响。")
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                    .sourceGlassCard()
                    officialCard
                    CustomSourceSections(search: search, bestPin: bestPin, currentPin: currentPin) { pin, _ in
                        choose(.custom(pin))
                    }
                }
                .padding(16)
            }
            .sourcePageBackground()
            .navigationTitle("音源优选")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { reload() } label: { Label("重新查询", systemImage: "arrow.clockwise") }
                        .disabled(isComparing)
                        .help("重新查询")
                }
            }
            .disabled(player.isSwitchingAudioQuality)
            .overlay {
                if player.isSwitchingAudioQuality {
                    ProgressView("正在切换音源…")
                        .padding(16)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, idealWidth: 560, minHeight: 560, idealHeight: 680)
        #endif
        .task { reload() }
        .onDisappear { search.cancel() }
        .onChange(of: player.currentTrack?.id) { id in
            if id != track.id { dismiss() }
        }
    }

    // MARK: - Official

    private var officialCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("官方音源 · \(track.provider.name)").font(Theme.Typography.cardTitle)
            switch officialState {
            case .loading:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取音质…").foregroundStyle(.secondary)
                }
            case .failed(let reason):
                Text(reason).font(.callout).foregroundStyle(.secondary)
            case .loaded:
                if official.isEmpty {
                    Text("官方音源暂无可播放音质").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(official) { option in
                    Button { choose(.official(option.quality)) } label: {
                        SourceOptionLabel(title: option.title, detail: "",
                                          isBest: best == .official(option.quality),
                                          isCurrent: isCurrentOfficial(option.quality))
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 6)
                }
            }
        }
        .sourceGlassCard()
    }

    private func loadOfficial() async {
        officialState = .loading
        official = []
        guard DownloadManager.shared.network.connected else {
            officialState = .failed(String(localized: "没有网络连接"))
            return
        }
        do {
            let options = AudioQualityOption.unified(try await NeteaseAPI.songAudioQualityOptions(id: track.id))
            guard !Task.isCancelled else { return }
            official = options
            officialState = .loaded
        } catch {
            guard !Task.isCancelled else { return }
            officialState = .failed(PlaybackFailure.describe(error))
        }
    }

    // MARK: - Current and best

    private var isCurrentTrack: Bool { player.currentTrack?.id == track.id }

    private var currentPin: CustomSourcePin? {
        guard isCurrentTrack, player.currentUnblockSourceID == .custom,
              let pinned = player.pinnedSource, pinned.trackID == track.id else { return nil }
        return pinned.pin
    }

    /// The served tier; a restored song that has not loaded yet still shows the badge's tier.
    private var servedQuality: AudioQuality? {
        if let served = player.servedQuality.flatMap(AudioQuality.init(rawValue:)) { return served }
        if case .quality(let level)? = player.audioQualityBadgeState { return AudioQuality(rawValue: level) }
        return nil
    }

    private func isCurrentOfficial(_ quality: AudioQuality) -> Bool {
        guard isCurrentTrack, player.currentUnblockSourceID == nil, !player.playsDownloadedCopy, let servedQuality else { return false }
        return DownloadSourceSearch.rank(servedQuality) == DownloadSourceSearch.rank(quality)
    }

    private var currentDescription: String {
        guard isCurrentTrack else { return "" }
        let quality = servedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "未知音质")
        if player.playsDownloadedCopy { return String(localized: "当前：已下载的文件 · \(quality)") }
        if let pin = currentPin {
            return String(localized: "当前：\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(quality)")
        }
        if let source = player.currentUnblockSourceID {
            return String(localized: "当前：\(source.displayName) · \(quality)")
        }
        return String(localized: "当前：官方音源 · \(quality)")
    }

    private var isComparing: Bool { search.isSearching || officialState == .loading }

    /// The highest tier on offer; the platform's own stream wins a tie.
    private var best: Best? {
        guard !isComparing else { return nil }
        let officialBest = official.max { DownloadSourceSearch.rank($0.quality) < DownloadSourceSearch.rank($1.quality) }
        let custom = search.best
        switch (officialBest, custom) {
        case let (o?, c?):
            return DownloadSourceSearch.rank(c.found.quality) > DownloadSourceSearch.rank(o.quality)
                ? .custom(c.pin, c.found.quality) : .official(o.quality)
        case let (o?, nil): return .official(o.quality)
        case let (nil, c?): return .custom(c.pin, c.found.quality)
        case (nil, nil): return nil
        }
    }

    private var bestPin: CustomSourcePin? {
        if case .custom(let pin, _)? = best { return pin }
        return nil
    }

    private var bestDescription: String {
        if isComparing { return String(localized: "正在比对官方音源与自定义音源…") }
        switch best {
        case .official(let quality)?:
            return String(localized: "官方音源 · \(AudioQualityOption.unifiedTitle(quality: quality))")
        case .custom(let pin, let quality)?:
            return String(localized: "\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(AudioQualityOption.unifiedTitle(quality: quality))")
        case nil:
            return String(localized: "没有可用的音源")
        }
    }

    private func isPlaying(_ best: Best?) -> Bool {
        switch best {
        case .official(let quality)?: return isCurrentOfficial(quality)
        case .custom(let pin, _)?: return currentPin == pin
        case nil: return false
        }
    }

    // MARK: - Actions

    private func reload() {
        search.start()
        Task { await loadOfficial() }
    }

    private func apply(_ best: Best) {
        switch best {
        case .official(let quality): choose(.official(quality))
        case .custom(let pin, _): choose(.custom(pin))
        }
    }

    private func choose(_ choice: PlaybackSourceChoice) {
        guard isCurrentTrack else { return }
        Task { await player.switchSource(to: choice) }
    }
}
