import SwiftUI

/// Show the last resolved stream quality until the next stream resolves.
struct NowPlayingQualityControl: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var settings = SettingsManager.shared
    @State private var qualities: [AudioQualityOption] = []
    @State private var externalQualities: [AudioQualityOption] = []
    @State private var loading = false
    @State private var failed = false
    @State private var showsQualitySheet = false
    @State private var sheetTab = 0

    private var currentQuality: AudioQuality? {
        player.servedQuality.flatMap(AudioQuality.init(rawValue:))
    }

    private var title: String {
        // KuGou can resolve a playable stream without reporting its encoding.
        // Keep the menu available without presenting the preference as fact.
        if player.audioQualityBadgeState == nil, player.currentTrack != nil {
            return String(localized: "音质")
        }
        switch player.audioQualityBadgeState {
        case .quality(let level):
            return AudioQuality(rawValue: level).map(qualityTitle) ?? String(localized: "音质")
        case .externalSource:
            return currentQuality.map(qualityTitle) ?? String(localized: "音质")
        case nil:
            return ""
        }
    }

    private func qualityTitle(_ quality: AudioQuality) -> String {
        account.provider(for: player.currentTrack?.id) == .qishui ? gearName(quality) : AudioQualityOption.unifiedTitle(quality: quality)
    }

    private var badgeQuality: AudioQuality? {
        switch player.audioQualityBadgeState {
        case .quality(let level): return AudioQuality(rawValue: level)
        case .externalSource: return currentQuality
        case nil: return nil
        }
    }

    /// The track plays from another source, so the platform's tiers do not apply.
    private var playsExternalSource: Bool { player.unblockSource != nil }

    /// The serving source's own tiers once loaded; until then the served tier
    /// alone. The served tier always shows the stream actually playing.
    private var externalOptions: [AudioQualityOption] {
        var options = externalQualities
        if let currentQuality {
            let served = AudioQualityOption(quality: currentQuality, title: player.externalQualityTitle
                ?? AudioQualityOption.unifiedTitle(quality: currentQuality))
            if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                if player.externalQualityTitle != nil { options[index] = served }
            } else {
                options.append(served)
            }
        }
        return AudioQualityOption.unified(options)
    }

    private var options: [AudioQualityOption] {
        if playsExternalSource { return externalOptions }
        if account.provider(for: player.currentTrack?.id) == .qishui {
            var options = qualities
            if let currentQuality {
                let servedOption = player.servedQishuiQualityOption.flatMap { $0.quality == currentQuality ? $0 : nil }
                if let index = options.firstIndex(where: { $0.quality == currentQuality }) {
                    if let servedOption, options[index].title == currentQuality.displayName {
                        options[index] = servedOption
                    }
                } else {
                    options.append(servedOption ?? .init(quality: currentQuality, title: currentQuality.displayName))
                }
            }
            // YinDuo/Qishui gear order: 全景声 first, then master/studio.
            let gearOrder: [AudioQuality] = [.sky, .jymaster, .hires, .jyeffect, .lossless, .exhigh, .higher, .standard]
            return options.sorted { (gearOrder.firstIndex(of: $0.quality) ?? 99) < (gearOrder.firstIndex(of: $1.quality) ?? 99) }
        }
        return AudioQualityOption.unified(qualities)
    }

    var body: some View {
        Group {
            // Keep the trigger separate from the scrubber gesture.
            if !title.isEmpty { qualityMenu }
        }
        .task(id: "\(player.currentTrack?.id ?? 0):\(account.offlineScope):\(player.currentUnblockSourceID?.rawValue ?? "")") {
            await loadQualities()
        }
    }

    private var qualityMenu: some View {
        Button { showsQualitySheet = true } label: {
            HStack(spacing: 4) {
                if player.isSwitchingAudioQuality {
                    ProgressView().controlSize(.mini).tint(.white)
                } else if let badgeQuality,
                          [AudioQuality.lossless, .hires, .jyeffect, .sky, .jymaster].contains(badgeQuality) {
                    QualityWaveMark()
                        .stroke(style: StrokeStyle(lineWidth: 0.85, lineCap: .round, lineJoin: .round))
                        .frame(width: 15, height: 11)
                }
                Text(title)
                    .lineLimit(1)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.70))
            .padding(.horizontal, 7)
            .frame(height: 21)
            .overlay {
                Capsule().strokeBorder(.white.opacity(0.28), lineWidth: 0.75)
            }
            .fixedSize(horizontal: true, vertical: false)
            .frame(maxWidth: .infinity, minHeight: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(title.isEmpty || player.currentTrack == nil || player.isSwitchingAudioQuality)
        .accessibilityLabel("当前音质")
        .accessibilityValue(title)
        .accessibilityHint("选择当前歌曲音质或总是最高")
        .accessibilityIdentifier("nowPlayingAudioQuality")
        .sheet(isPresented: $showsQualitySheet) { qualitySheet }
    }

    /// Qishui's own gear sheet (YinDuo layout), unless an imported source
    /// is serving the track — then its tiers apply instead.
    private var isQishuiSheet: Bool {
        !playsExternalSource && account.provider(for: player.currentTrack?.id) == .qishui
    }

    private var qualitySheet: some View {
        Group {
            if isQishuiSheet { qishuiGearSheet } else { capsuleSheet }
        }
        #if os(iOS)
        .presentationDetents(isQishuiSheet ? [.fraction(0.85)] : [.height(190)])
        .presentationDragIndicator(.visible)
        #else
        .frame(width: 460, height: isQishuiSheet ? 560 : 190)
        #endif
    }

    /// Dark gear list: 自动选择， then the tiers this song actually serves
    /// with their measured kbps/format. Picking one persists `qishuiGear`
    /// and re-resolves the current song at that tier (highest below it
    /// when the song does not serve it).
    private var qishuiGearSheet: some View {
        VStack(spacing: 0) {
            HStack(spacing: 34) {
                sheetTabButton(String(localized: "音质"), 0)
                sheetTabButton(String(localized: "音效"), 1)
            }
            .frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) {
                Button { showsQualitySheet = false } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Circle().fill(.white.opacity(0.12)))
                }
                .buttonStyle(.plain)
                .padding(.trailing, 16)
                .accessibilityLabel("关闭")
            }
            .padding(.top, 22)
            .padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    speakerCard
                    if sheetTab == 0 { gearList } else { effectGrid }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 30)
            }
        }
        .background(Color(white: 0.13).ignoresSafeArea())
    }

    private func sheetTabButton(_ title: String, _ index: Int) -> some View {
        Button { withAnimation(.easeOut(duration: 0.2)) { sheetTab = index } } label: {
            VStack(spacing: 5) {
                Text(title)
                    .font(.system(size: 17, weight: sheetTab == index ? .semibold : .regular))
                    .foregroundStyle(sheetTab == index ? .white : .white.opacity(0.5))
                Capsule()
                    .fill(sheetTab == index ? Color(red: 0.2, green: 0.75, blue: 1) : .clear)
                    .frame(width: 16, height: 3)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var speakerCard: some View {
        Toggle(isOn: $settings.speakerEnhancement) {
            VStack(alignment: .leading, spacing: 3) {
                Text("当前为扬声器播放")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                Text("外放听感增强：切掉手机喇叭放不出的超低频")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
        .tint(Color(red: 0.2, green: 0.75, blue: 1))
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(.white.opacity(0.08)))
    }

    @ViewBuilder
    private var effectGrid: some View {
        if [.sky, .hires].contains(settings.qishuiGear) {
            Text("当前档位（全景声 / 录音室音质）不叠加音效，选一个音效会自动退回极高音质。")
                .font(.system(size: 12))
                .foregroundStyle(.orange)
        }
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 10),
                            GridItem(.flexible(), spacing: 10)], spacing: 10) {
            ForEach(AudioEffectPreset.allCases.filter { $0 != .none }) { preset in
                let selected = settings.audioEffect == preset
                Button { pickEffect(preset) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(preset.title)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text("SVIP")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.22),
                                            in: RoundedRectangle(cornerRadius: 5))
                        }
                        Text(preset.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(.white.opacity(0.55))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(selected ? Color(red: 0.1, green: 0.45, blue: 0.55)
                                       : .white.opacity(0.07)))
                    .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(selected ? Color(red: 0.2, green: 0.75, blue: 1) : .clear,
                                lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
    }

    private func pickEffect(_ preset: AudioEffectPreset) {
        // Tapping the active effect turns it off （原声）.
        settings.audioEffect = settings.audioEffect == preset ? .none : preset
        // Qishui rule: 全景声/录音室 cannot stack effects.
        if settings.audioEffect != .none, [.sky, .hires].contains(settings.qishuiGear) {
            settings.qishuiGear = .exhigh
            Task { await player.switchAudioQuality(to: .exhigh, alwaysHighest: false) }
        }
    }

    private var gearList: some View {
            VStack(alignment: .leading, spacing: 0) {
                gearRow(name: String(localized: "自动选择"),
                        detail: String(localized: "极高音质，起播最快"),
                        premium: false, selected: settings.qishuiGear == .auto) {
                    pickGear(.auto)
                }
                ForEach(options) { option in
                    gearRow(name: gearName(option.quality),
                            detail: gearDetail(option),
                            premium: [.sky, .jymaster, .hires, .jyeffect, .lossless].contains(option.quality),
                            selected: settings.qishuiGear == QishuiGear(option.quality)) {
                        pickGear(QishuiGear(option.quality))
                    }
                }
                if loading {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).tint(.white)
                        Text("正在获取音质…").foregroundStyle(.white.opacity(0.6))
                    }
                    .font(Theme.Typography.caption)
                    .padding(.vertical, 14)
                } else if failed {
                    Button("重新获取音质列表") { Task { await loadQualities() } }
                        .font(Theme.Typography.caption.weight(.semibold))
                        .foregroundStyle(Color(red: 0.35, green: 0.8, blue: 1))
                        .padding(.vertical, 14)
                }
                Text("全景声、录音室音质不能叠加音效（汽水同规则）。高清臻音 / 超清母带只有部分歌曲有，这首没下发就不显示。")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.55))
                    .padding(.top, 18)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func gearRow(name: String, detail: String, premium: Bool,
                         selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 8) {
                        Text(name)
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(premium ? Color.yellow : Color.white)
                        if premium {
                            Text("SVIP")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white.opacity(0.85))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Color.white.opacity(0.22), in: RoundedRectangle(cornerRadius: 5))
                        }
                    }
                    if !detail.isEmpty {
                        Text(detail)
                            .font(.subheadline)
                            .foregroundStyle(.white.opacity(0.55))
                    }
                }
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(Color(red: 0.2, green: 0.75, blue: 1), in: Circle())
                }
            }
            .padding(.vertical, 13)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func pickGear(_ gear: QishuiGear) {
        settings.qishuiGear = gear
        showsQualitySheet = false
        Task { await player.switchAudioQuality(to: gear.audioQuality, alwaysHighest: false) }
    }

    private func gearName(_ quality: AudioQuality) -> String {
        switch quality {
        case .sky: return String(localized: "全景声")
        case .jymaster: return String(localized: "超清母带")
        case .hires: return String(localized: "录音室音质")
        case .jyeffect: return String(localized: "高清臻音")
        case .lossless: return String(localized: "无损音质")
        case .exhigh: return String(localized: "极高音质")
        case .higher: return String(localized: "较高音质")
        case .standard: return String(localized: "标准音质")
        }
    }

    private func gearDetail(_ option: AudioQualityOption) -> String {
        let stream = [option.bitrateKbps.map { "\($0)k" }, option.format]
            .compactMap { $0 }.joined(separator: " ")
        let blurb: String
        switch option.quality {
        case .sky: blurb = String(localized: "无损全面升级，沉浸式空间环绕音感")
        case .hires: blurb = String(localized: "还原录音室效果，更通透纯净")
        case .lossless: blurb = String(localized: "真无损，官方出品，原汁原味")
        default: blurb = ""
        }
        return [blurb, stream].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Beans-style horizontal capsule picker for the quality tiers.
    private var capsuleSheet: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("音质").font(Theme.Typography.cardTitle)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(options) { option in
                        qualityCapsule(option.title,
                                       selected: !settings.alwaysHighestAudioQuality
                                           && settings.audioQuality == option.quality) {
                            showsQualitySheet = false
                            Task { await player.switchAudioQuality(to: option.quality, alwaysHighest: false) }
                        }
                    }
                    qualityCapsule(String(localized: "总是最高"), selected: settings.alwaysHighestAudioQuality) {
                        let target = !settings.alwaysHighestAudioQuality
                        showsQualitySheet = false
                        Task { await player.switchAudioQuality(to: target ? nil : settings.audioQuality,
                                                               alwaysHighest: target) }
                    }
                }
                .padding(.vertical, 2)
            }
            if loading {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在获取音质…").foregroundStyle(.secondary)
                }
                .font(Theme.Typography.caption)
            } else if failed && !playsExternalSource {
                Button("重新获取音质列表") { Task { await loadQualities() } }
                    .font(Theme.Typography.caption.weight(.semibold))
                    .foregroundStyle(Theme.accent)
            } else if options.isEmpty {
                Text("当前音源暂无可切换音质")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .sourcePageBackground()
    }

    private func qualityCapsule(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if selected { Image(systemName: "checkmark").font(.caption.weight(.bold)) }
                Text(title).font(.subheadline.weight(.semibold)).lineLimit(1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .foregroundStyle(selected ? Color.white : Color.primary)
            .background(selected ? AnyShapeStyle(Theme.accentGradient)
                                 : AnyShapeStyle(Color.primary.opacity(0.07)), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @MainActor
    private func loadQualities() async {
        guard let track = player.currentTrack else { qualities = []; externalQualities = []; return }
        let id = track.id
        if let source = player.currentUnblockSourceID {
            externalQualities = []
            loading = true
            failed = false
            let result = await UnblockResolver.qualityOptions(for: track, source: source)
            guard !Task.isCancelled, player.currentTrack?.id == id,
                  player.currentUnblockSourceID == source else { return }
            externalQualities = result
            loading = false
            return
        }
        let scope = account.offlineScope
        qualities = []
        loading = true
        failed = false
        do {
            let result = try await NeteaseAPI.songAudioQualityOptions(id: id)
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            qualities = result
            loading = false
        } catch {
            guard !Task.isCancelled, player.currentTrack?.id == id, account.offlineScope == scope else { return }
            loading = false
            failed = true
        }
    }
}
/// Three flowing strokes identify lossless/high-resolution audio without a
/// disclosure arrow. The mark remains crisp at the compact badge size.
private struct QualityWaveMark: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let width = rect.width * 0.72
        for wave in 0..<3 {
            let offset = CGFloat(wave) * rect.width * 0.14
            for step in 0...32 {
                let t = CGFloat(step) / 32
                let point = CGPoint(
                    x: rect.minX + offset + width * t,
                    y: rect.midY - sin(t * .pi * 2) * rect.height * 0.38
                )
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
        }
        return path
    }
}
