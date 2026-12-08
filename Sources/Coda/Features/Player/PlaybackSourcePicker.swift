import SwiftUI

/// 音源优选: the platform's own tiers beside every custom source's answers
/// for the song that is playing. Picking one moves playback there at the
/// current position; the best is marked, and can be applied automatically.
struct PlaybackSourcePicker: View {
    let track: Track
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var network = NetworkKindMonitor.shared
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
                VStack(alignment: .leading, spacing: 16) {
                    // 当前歌曲与正在播放的音源， like the official page.
                    VStack(alignment: .leading, spacing: 6) {
                        Text(track.name).font(.title3.weight(.bold)).lineLimit(2)
                        Text(currentDescription)
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                    }
                    .sourceGlassCard()

                    Text("期望音质")
                        .font(.headline).foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    VStack(alignment: .leading, spacing: 18) {
                        expectedQualitySlider(cellular: false)
                        Divider()
                        expectedQualitySlider(cellular: true)
                        Divider()
                        Toggle(isOn: $settings.preferAtmos) {
                            HStack(spacing: 10) {
                                Image(systemName: "headphones").foregroundStyle(Theme.accent)
                                Text("优先全景声").font(.body.weight(.semibold))
                            }
                        }
                        .tint(Theme.accent)
                    }
                    .sourceGlassCard()

                    Text("按当前网络使用对应的期望音质：标准 128k、较高 192k、极高 320k、无损 16bit、Hi-Res 24bit；“母带”只在找不到母带时降级，“最高”为音源可提供的最高音质。音源达不到期望音质时，使用能找到的最高音质。开启“优先全景声”后先查找杜比全景声等全景声版本，没有时按期望音质播放，从下一首歌开始生效。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

                    VStack(alignment: .leading, spacing: 12) {
                        Button { if let best { apply(best) } } label: {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("切换到最佳音源").font(Theme.Typography.cardTitle)
                                        .foregroundStyle(.primary)
                                    Text(bestDescription)
                                        .font(.subheadline).foregroundStyle(.secondary).lineLimit(2)
                                }
                                Spacer(minLength: 8)
                                if isComparing {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(best == nil || isComparing || isPlaying(best))
                        Toggle("播放时自动优选", isOn: $settings.autoPreferSource)
                            .tint(Theme.accent)
                    }
                    .sourceGlassCard()

                    Text("在已查到的结果中切换到音质最高的一个，只影响当前歌曲。可点右上角「查询其余」重新查询补全。开启自动优选后，每首歌开始播放时比对官方音源与自定义音源，自定义音源能提供更高音质时自动切换；已下载的歌曲不受影响。")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)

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
                    Button { reload() } label: { Label("查询其余", systemImage: "magnifyingglass") }
                        .disabled(isComparing)
                        .help("查询其余")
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

    /// One network's 期望音质 slider: 标准/较高/极高/无损/Hi-Res/母带/最高.
    private func expectedQualitySlider(cellular: Bool) -> some View {
        let expected = settings.expectedQuality(cellular: cellular)
        let stops = ExpectedQuality.allCases
        let index = stops.firstIndex(of: expected) ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: cellular ? "antenna.radiowaves.left.and.right" : "wifi")
                    .foregroundStyle(Theme.accent)
                Text(cellular ? "蜂窝网络" : "Wi-Fi").font(.body.weight(.semibold))
                if cellular == network.isCellular {
                    Text("当前网络")
                        .font(Theme.Typography.badge)
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.accent.opacity(0.12), in: Capsule())
                }
                Spacer()
                Text(expected.displayName).foregroundStyle(.secondary)
            }
            Slider(
                value: Binding(
                    get: { Double(index) },
                    set: { settings.setExpectedQuality(stops[min(max(Int($0.rounded()), 0), stops.count - 1)],
                                                       cellular: cellular) }
                ),
                in: 0...Double(stops.count - 1), step: 1
            )
            .tint(Theme.accent)
            HStack(spacing: 0) {
                ForEach(Array(stops.enumerated()), id: \.offset) { stopIndex, stop in
                    Button { settings.setExpectedQuality(stop, cellular: cellular) } label: {
                        Text(stop.displayName)
                            .font(.caption.weight(stop == expected ? .semibold : .regular))
                            .foregroundStyle(stop == expected ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity,
                                   alignment: stopIndex == 0 ? .leading
                                       : stopIndex == stops.count - 1 ? .trailing : .center)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(stop == expected ? [.isSelected] : [])
                }
            }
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
        // The external title already carries the bitrate ("无损 · 887 kbps").
        let quality = player.externalQualityTitle
            ?? player.servedQishuiQualityOption?.title
            ?? servedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) }
            ?? String(localized: "未知音质")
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
        // 优先全景声： an Atmos （沉浸环绕声） official stream beats any
        // stereo tier the custom sources offer.
        if settings.preferAtmos, official.contains(where: { $0.quality == .sky }) {
            return .official(.sky)
        }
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
            let title = official.first { $0.quality == quality }?.title
                ?? AudioQualityOption.unifiedTitle(quality: quality)
            return String(localized: "官方音源 · \(title)")
        case .custom(let pin, let quality)?:
            let title = AudioQualityOption.unifiedTitle(
                quality: quality, bitrate: search.best?.found.bitrate, estimated: true)
            return String(localized: "\(pin.sourceName) · \(CustomSourcePin.platformName(pin.platform)) · \(title)")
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
