import SwiftUI
import UniformTypeIdentifiers

/// Pickers and alerts for the custom-source section, hosted on the settings
/// Form (iOS dismisses presentations hosted on a Section when the List re-renders).
@MainActor
final class CustomSourcesPresentation: ObservableObject {
    @Published var showsLinkPrompt = false
    @Published var link = ""
    @Published var isImporting = false
    @Published var importError: String?
    @Published var pendingDeletion: CustomSource?

    /// Every file stays pickable (`.item`): scripts arrive with any extension
    /// or type the providing app gave them, and the store checks the content.
    static let scriptContentTypes: [UTType] = [.item, .data, .javaScript, .plainText]

    func importFiles(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls) where urls.count == 1:
            importFile(urls[0])
        case .success(let urls):
            importFiles(urls)
        case .failure(let error):
            if (error as NSError).code != NSUserCancelledError { importError = error.localizedDescription }
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let files: [(data: Data?, url: URL)] = urls.map { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return (try? Data(contentsOf: url), url)
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            var imported = 0
            var failures: [String] = []
            for file in files {
                do {
                    guard let data = file.data else { throw CocoaError(.fileReadUnknown) }
                    _ = try await CustomSourceStore.shared.importScript(data, fileName: file.url.lastPathComponent)
                    imported += 1
                } catch {
                    failures.append("\(file.url.lastPathComponent)：\(error.localizedDescription)")
                }
            }
            if failures.isEmpty {
                ToastCenter.shared.show(String(localized: "已导入 \(imported) 个音源"))
            } else {
                importError = String(localized: "已导入 \(imported) 个音源，\(failures.count) 个失败：") + "\n" + failures.joined(separator: "\n")
            }
        }
    }

    func importFile(_ url: URL) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            run { try await CustomSourceStore.shared.importScript(data, fileName: url.lastPathComponent) }
        } catch {
            importError = error.localizedDescription
        }
    }

    func importLink(_ address: String) {
        run { try await CustomSourceStore.shared.importOnline(address) }
    }

    func exportToClipboard() {
        do {
            Platform.copyToPasteboard(string: try CustomSourceStore.shared.exportData())
            ToastCenter.shared.show(String(localized: "已复制 \(CustomSourceStore.shared.sources.count) 个音源到剪贴板"))
        } catch {
            importError = error.localizedDescription
        }
    }

    func importFromClipboard() {
        guard !isImporting else { return }
        guard let text = Platform.pasteboardString, !text.isEmpty else {
            importError = String(localized: "剪贴板里没有音源")
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let count = try await CustomSourceStore.shared.importData(text)
                ToastCenter.shared.show(String(localized: "已从剪贴板导入 \(count) 个音源"))
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    /// Paste-import from the manager page's text field (same path as clipboard).
    func importText(_ text: String) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let count = try await CustomSourceStore.shared.importData(trimmed)
                ToastCenter.shared.show(String(localized: "已导入 \(count) 个音源"))
            } catch {
                importError = error.localizedDescription
            }
        }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> CustomSource) {
        guard !isImporting else {
            ToastCenter.shared.show(String(localized: "正在导入音源，请稍候"))
            return
        }
        isImporting = true
        Task { @MainActor in
            defer { isImporting = false }
            do {
                let source = try await operation()
                if case .failed(let message) = CustomSourceStore.shared.statuses[source.id] {
                    importError = String(localized: "已导入「\(source.name)」，但加载失败：\(message)")
                } else {
                    ToastCenter.shared.show(String(localized: "已导入「\(source.name)」"))
                }
            } catch {
                importError = error.localizedDescription
            }
        }
    }
}

/// Settings → 自定义音源: scripts the user imports in the LX Music custom-source

/// Beans-style glass card (rounded 22) shared by the source-settings pages.
struct SourceGlassCard: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .compatGlass(in: RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

extension View {
    func sourceGlassCard() -> some View { modifier(SourceGlassCard()) }

    /// Grouped backdrop behind the source cards.
    func sourcePageBackground() -> some View {
        modifier(SourcePageBackground())
    }
}

private struct SourcePageBackground: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    func body(content: Content) -> some View {
        content.background {
            Theme.LikedMusic.groupedBackground(colorScheme).ignoresSafeArea()
        }
    }
}

/// Settings → 音源与音质, laid out like Beans: 播放来源 segmented control,
/// per-network quality capsules （官方 + 第三方）, cross-platform fallback
/// toggle, and the 管理 / 导入音源 entry into the source manager page.
struct SourceQualitySettingsSection: View {
    @EnvironmentObject private var settings: SettingsManager
    @ObservedObject private var store = CustomSourceStore.shared
    @ObservedObject private var network = NetworkKindMonitor.shared
    @ObservedObject var presentation: CustomSourcesPresentation

    private enum NetworkBucket { case wifi, cellular }

    private static let officialOptions: [(quality: AudioQuality, title: String)] = [
        (.standard, "标准"), (.higher, "更高"), (.exhigh, "极高"),
        (.lossless, "无损"), (.hires, "Hi-Res"), (.jymaster, "Master"),
    ]

    var body: some View {
        Section {
            sourcePreferenceRow
            networkQualityToggle
            if settings.qualityByNetwork {
                qualityBlock(.wifi)
                qualityBlock(.cellular)
            } else {
                qualityBlock(nil)
            }
            crossPlatformToggle
            NavigationLink {
                CustomSourcesPage(presentation: presentation)
            } label: {
                LabeledContent {
                    Text("\(store.sources.count) 个")
                        .foregroundStyle(.secondary)
                } label: {
                    Label("管理 / 导入音源", systemImage: "shippingbox")
                }
            }
            if presentation.isImporting { ProgressView("正在导入音源…") }
        } header: {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text("音源与音质")
                        .font(Theme.Typography.cardTitle)
                        .foregroundStyle(.primary)
                        .textCase(nil)
                    Text(settings.qualityByNetwork
                         ? "已按 Wi-Fi / 蜂窝网络分别选择"
                         : "播放来源与音质偏好")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
            }
            .padding(.vertical, 4)
        } footer: {
            Text("Coda 不提供、也不推荐任何音源，导入的脚本及其访问的服务由你自行选择并承担责任，请遵守所在地法律法规。下载功能只使用这里启用的音源，下载内容仅供个人学习和欣赏，请勿传播。")
        }
        .task { await store.loadEnabled() }
    }

    private var sourcePreferenceRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("播放来源").font(.body.weight(.semibold))
            Picker("播放来源", selection: $settings.sourcePreference) {
                ForEach(PlaybackSourcePreference.allCases) { preference in
                    Text(preference.displayName).tag(preference)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Text(settings.sourcePreference.detail)
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private var networkQualityToggle: some View {
        Toggle(isOn: $settings.qualityByNetwork) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("按网络类型选择音质")
                Text("当前网络：\(network.isCellular ? "蜂窝数据" : "Wi-Fi")")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(Theme.accent)
    }

    private var crossPlatformToggle: some View {
        Toggle(isOn: $settings.crossPlatformFallback) {
            VStack(alignment: .leading, spacing: Theme.Spacing.tight) {
                Text("播放失败时切换平台").font(.body.weight(.semibold))
                Text("当前平台及其音源失败后，会匹配其它平台的同一首歌曲并交给已启用音源解析。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .tint(Theme.accent)
        .disabled(settings.sourcePreference == .thirdParty)
    }

    /// One network's （or the single) 官方音质 + 第三方音源 capsule rows.
    private func qualityBlock(_ bucket: NetworkBucket?) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if let bucket {
                let isCurrent = (bucket == .cellular) == network.isCellular
                HStack(spacing: 8) {
                    Image(systemName: bucket == .wifi ? "wifi" : "antenna.radiowaves.left.and.right")
                    Text(bucket == .wifi ? "Wi-Fi" : "蜂窝数据")
                        .font(.body.weight(.semibold))
                    if isCurrent {
                        Text("当前")
                            .font(Theme.Typography.badge)
                            .foregroundStyle(Theme.accent)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Theme.accent.opacity(0.12), in: Capsule())
                    }
                }
            }
            Text("官方音质")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            capsuleGrid(Self.officialOptions.map(\.title),
                        selectedIndex: Self.officialOptions.firstIndex {
                            $0.quality == officialQuality(bucket)
                        }) { index in
                setOfficialQuality(Self.officialOptions[index].quality, bucket: bucket)
            }
            Text("第三方音源")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
            capsuleGrid(ThirdPartyQuality.allCases.map(\.displayName),
                        selectedIndex: ThirdPartyQuality.allCases.firstIndex(of: thirdPartyQuality(bucket))) { index in
                setThirdPartyQuality(ThirdPartyQuality.allCases[index], bucket: bucket)
            }
        }
        .padding(.vertical, 4)
    }

    private func capsuleGrid(_ titles: [String], selectedIndex: Int?,
                             select: @escaping (Int) -> Void) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 72), spacing: 8, alignment: .leading)],
                  alignment: .leading, spacing: 8) {
            ForEach(Array(titles.enumerated()), id: \.offset) { index, title in
                let selected = index == selectedIndex
                Button { select(index) } label: {
                    Text(title)
                        .font(.subheadline.weight(selected ? .semibold : .regular))
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .foregroundStyle(selected ? Theme.accent : Color.primary)
                        .background(selected ? Theme.accent.opacity(0.12) : Color.clear, in: Capsule())
                        .overlay {
                            Capsule().strokeBorder(
                                selected ? Color.clear : Color.primary.opacity(0.18), lineWidth: 1)
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
    }

    private func officialQuality(_ bucket: NetworkBucket?) -> AudioQuality {
        switch bucket {
        case .wifi: return settings.wifiOfficialQuality
        case .cellular: return settings.cellularOfficialQuality
        case nil: return settings.alwaysHighestAudioQuality ? .jymaster : settings.audioQuality
        }
    }

    private func setOfficialQuality(_ quality: AudioQuality, bucket: NetworkBucket?) {
        switch bucket {
        case .wifi: settings.wifiOfficialQuality = quality
        case .cellular: settings.cellularOfficialQuality = quality
        case nil: break
        }
        // Keep the single preference (player page, downloads) in step when
        // this bucket is the one in use.
        let inUse = bucket == nil || (bucket == .cellular) == network.isCellular
        if inUse { settings.applyOfficialQuality(quality, alwaysHighest: false) }
    }

    private func thirdPartyQuality(_ bucket: NetworkBucket?) -> ThirdPartyQuality {
        switch bucket {
        case .cellular: return settings.cellularThirdPartyQuality
        case .wifi, nil: return settings.wifiThirdPartyQuality
        }
    }

    private func setThirdPartyQuality(_ quality: ThirdPartyQuality, bucket: NetworkBucket?) {
        switch bucket {
        case .wifi, nil: settings.wifiThirdPartyQuality = quality
        case .cellular: settings.cellularThirdPartyQuality = quality
        }
        if settings.alwaysHighestAudioQuality { settings.alwaysHighestAudioQuality = false }
    }
}

/// Beans-style standalone source manager: header card, import card
/// （文本/链接/文件）, and one inner card per source with inline actions.
/// All store logic is unchanged; only the layout moved out of the Form.
struct CustomSourcesPage: View {
    @ObservedObject private var store = CustomSourceStore.shared
    @ObservedObject var presentation: CustomSourcesPresentation
    @StateObject private var fileImporter = FilePicker()
    @Environment(\.openURL) private var openURL
    @State private var importMode = ImportMode.text
    @State private var importText = ""
    @State private var importLink = ""

    private enum ImportMode: String, CaseIterable, Identifiable {
        case text = "文本", link = "链接", file = "文件"
        var id: String { rawValue }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                headerCard
                importCard
                listCard
                Text("启用的音源按列表顺序依次尝试；下载功能只使用这里启用的音源。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 4)
            }
            .padding(16)
        }
        .sourcePageBackground()
        .navigationTitle("自定义音源")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .filePickerHost(fileImporter)
        .task { await store.loadEnabled() }
    }

    private var headerCard: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("导入与管理")
                    .font(Theme.Typography.cardTitle)
                Text("导入 LX 格式音源脚本，启用后在官方播不了时按顺序尝试。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                if store.hasEnabledSources {
                    HStack(spacing: 16) {
                        Button { store.measureLatencies() } label: {
                            Label(store.isMeasuringLatency ? "正在检测延迟…" : "检测全部延迟",
                                  systemImage: "speedometer")
                                .font(Theme.Typography.caption.weight(.semibold))
                        }
                        .disabled(store.isMeasuringLatency)
                        if store.canSortByLatency {
                            Button { store.sortByLatency() } label: {
                                Label("按延迟排序", systemImage: "arrow.up.arrow.down")
                                    .font(Theme.Typography.caption.weight(.semibold))
                            }
                            .disabled(store.isMeasuringLatency)
                        }
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Theme.accent)
                    .padding(.top, 2)
                }
            }
            Spacer(minLength: 8)
            Text("\(store.sources.count)")
                .font(.title3.weight(.bold).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .sourceGlassCard()
    }

    private var importCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("导入音源").font(Theme.Typography.cardTitle)
                Spacer()
                Picker("导入方式", selection: $importMode) {
                    ForEach(ImportMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .frame(width: 180)
                .labelsHidden()
            }
            switch importMode {
            case .text:
                TextEditor(text: $importText)
                    .font(.footnote.monospaced())
                    .frame(height: 96)
                    .padding(8)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(alignment: .topLeading) {
                        if importText.isEmpty {
                            Text("粘贴音源脚本或导出的音源文本")
                                .font(.footnote)
                                .foregroundStyle(.tertiary)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 16)
                                .allowsHitTesting(false)
                        }
                    }
            case .link:
                TextField("https://", text: $importLink)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                    .padding(12)
                    .background(Color.primary.opacity(0.05),
                                in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            case .file:
                Text("从文件选择音源脚本，可多选。")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            Button { runImport() } label: {
                HStack(spacing: 8) {
                    if presentation.isImporting { ProgressView().controlSize(.small).tint(.white) }
                    Text(presentation.isImporting ? "正在导入…" : "识别并导入")
                        .font(.body.weight(.semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
                .foregroundStyle(.white)
                .background(Color.primary, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(presentation.isImporting || !canImport)
            .opacity(canImport ? 1 : 0.45)
            HStack(spacing: 16) {
                Button { presentation.importFromClipboard() } label: {
                    Label("从剪贴板导入", systemImage: "square.and.arrow.down")
                }
                Button { presentation.exportToClipboard() } label: {
                    Label("导出到剪贴板", systemImage: "square.and.arrow.up")
                }
                .disabled(store.sources.isEmpty)
                Spacer()
            }
            .font(Theme.Typography.caption.weight(.semibold))
            .buttonStyle(.plain)
            .foregroundStyle(Theme.accent)
        }
        .sourceGlassCard()
    }

    private var canImport: Bool {
        switch importMode {
        case .text: return !importText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .link: return !importLink.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .file: return true
        }
    }

    private func runImport() {
        switch importMode {
        case .text:
            presentation.importText(importText)
            importText = ""
        case .link:
            presentation.importLink(importLink.trimmingCharacters(in: .whitespacesAndNewlines))
            importLink = ""
        case .file:
            fileImporter.present(CustomSourcesPresentation.scriptContentTypes, asCopy: true,
                                 allowsMultipleSelection: true) { [presentation] in
                presentation.importFiles($0)
            }
        }
    }

    private var listCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("音源列表").font(Theme.Typography.cardTitle)
                Spacer()
                Text("\(store.sources.filter(\.isEnabled).count) 个已启用")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if store.sources.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform.slash")
                        .font(.title2)
                        .foregroundStyle(.tertiary)
                    Text("还没有音源，从上面导入一个吧")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 20)
            }
            ForEach(store.sources) { source in
                sourceCard(source)
            }
        }
        .sourceGlassCard()
    }

    private func sourceCard(_ source: CustomSource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                availabilityDot(source)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(source.name).font(.body.weight(.medium)).lineLimit(1)
                        latency(source)
                    }
                    if let detail = Self.detail(source) {
                        Text(detail)
                            .font(Theme.Typography.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 8)
                Toggle("", isOn: Binding(get: { source.isEnabled },
                                          set: { store.setEnabled(source.id, $0) }))
                    .labelsHidden()
                    .tint(Theme.accent)
            }
            status(source)
            if let notice = store.updateNotices[source.id] {
                VStack(alignment: .leading, spacing: 2) {
                    Text(notice.log)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(3)
                    if let url = notice.url {
                        Button("查看更新") { openURL(url) }
                            .font(Theme.Typography.caption)
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                    }
                }
            }
            actionRow(source)
        }
        .padding(14)
        .background(Color.primary.opacity(0.05),
                    in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        }
    }

    private func actionRow(_ source: CustomSource) -> some View {
        let index = store.sources.firstIndex(of: source)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                smallButton("重新加载", "arrow.clockwise") {
                    Task { await store.reload(source.id) }
                }
                if source.isEnabled {
                    smallButton("检测", "speedometer") { store.measureLatency(source.id) }
                }
                if let address = source.sourceURL {
                    smallButton("重新下载", "arrow.down.circle") { presentation.importLink(address) }
                }
                if let index, index > 0 {
                    smallButton("上移", "arrow.up") {
                        store.move(fromOffsets: [index], toOffset: index - 1)
                    }
                }
                if let index, index < store.sources.count - 1 {
                    smallButton("下移", "arrow.down") {
                        store.move(fromOffsets: [index], toOffset: index + 2)
                    }
                }
                smallButton("删除", "trash", destructive: true) {
                    presentation.pendingDeletion = source
                }
            }
        }
    }

    private func smallButton(_ title: String, _ systemImage: String, destructive: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .foregroundStyle(destructive ? Color.red : Color.primary)
                .background(Color.primary.opacity(0.07), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Green when the script loaded and declared platforms, red when it failed,
    /// gray (breathing while loading) when it is off or not loaded yet.
    private func availabilityDot(_ source: CustomSource) -> some View {
        let status = store.statuses[source.id] ?? .idle
        let (color, label): (Color, String) = {
            guard source.isEnabled else { return (.gray, String(localized: "已停用")) }
            switch status {
            case .ready: return (.green, String(localized: "可用"))
            case .failed: return (.red, String(localized: "不可用"))
            case .loading: return (.gray, String(localized: "加载中…"))
            case .idle: return (.gray, String(localized: "未加载"))
            }
        }()
        return StatusDot(color: color, isChecking: source.isEnabled && status == .loading, help: label,
                         accessibilityLabel: String(localized: "音源状态：\(label)"))
    }

    /// "320 ms" beside the name, colored by how long a song would take to start.
    @ViewBuilder
    private func latency(_ source: CustomSource) -> some View {
        switch store.latencies[source.id] {
        case .measuring:
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("正在检测延迟…")
        case .measured(let milliseconds):
            Text(verbatim: "\(milliseconds) ms")
                .font(Theme.Typography.caption.monospacedDigit())
                .foregroundStyle(Self.latencyColor(milliseconds))
                .fixedSize()
                .help("从请求播放地址到收到音频数据的时间")
                .accessibilityLabel("延迟 \(milliseconds) 毫秒")
        case .failed:
            Text("检测失败")
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .fixedSize()
        case nil:
            EmptyView()
        }
    }

    static func latencyColor(_ milliseconds: Int) -> Color {
        switch milliseconds {
        case ..<1000: return .green
        case ..<3000: return .orange
        default: return .red
        }
    }

    /// Why the latency check failed; shown only when the script itself loaded.
    private func latencyFailure(_ source: CustomSource) -> String? {
        if case .failed(let message) = store.latencies[source.id] { return message }
        return nil
    }

    @ViewBuilder
    private func status(_ source: CustomSource) -> some View {
        switch store.statuses[source.id] ?? .idle {
        case .loading:
            Text("正在加载…")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
        case .failed(let message):
            Text(message)
                .font(Theme.Typography.caption)
                .foregroundStyle(.red)
                .lineLimit(3)
        case .idle, .ready:
            if let summary = Self.capabilitySummary(source.capabilities) {
                Text(summary)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
            }
            if let message = latencyFailure(source) {
                Text(message)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.red)
                    .lineLimit(3)
            }
        }
    }

    /// "v1.2 · 作者"; versions already spelled with a leading v keep it once.
    static func detail(_ source: CustomSource) -> String? {
        let version = source.version.trimmingCharacters(in: .whitespaces)
        let versionText = version.isEmpty ? nil
            : (version.first.map { $0 == "v" || $0 == "V" } == true ? version : "v\(version)")
        let parts = [versionText, source.author.isEmpty ? nil : source.author].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static let platformNames = ["wy": "网易云", "tx": "QQ 音乐", "kg": "酷狗", "kw": "酷我", "mg": "咪咕"]

    /// "网易云、QQ 音乐 · 最高 flac".
    static func capabilitySummary(_ capabilities: [String: [String]]?) -> String? {
        guard let capabilities, !capabilities.isEmpty else { return nil }
        let order = ["wy", "tx", "kg", "kw", "mg"]
        let names = order.filter { capabilities[$0] != nil }.compactMap { platformNames[$0] }
        let best = CustomUnblockSource.tokenOrder.last { token in capabilities.values.contains { $0.contains(token) } }
        return names.joined(separator: "、") + (best.map { " · 最高 \($0)" } ?? "")
    }
}

struct CustomSourcesPresenter: ViewModifier {
    @ObservedObject var presentation: CustomSourcesPresentation

    func body(content: Content) -> some View {
        content
            .alert("从链接导入", isPresented: $presentation.showsLinkPrompt) {
                TextField("https://", text: $presentation.link)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                Button("导入") { presentation.importLink(presentation.link) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("输入音源脚本的下载地址")
            }
            .alert("导入失败", isPresented: Binding(get: { presentation.importError != nil },
                                                set: { if !$0 { presentation.importError = nil } })) {
                Button("好", role: .cancel) { presentation.importError = nil }
            } message: {
                Text(presentation.importError ?? "")
            }
            .alert("删除音源？", isPresented: Binding(get: { presentation.pendingDeletion != nil },
                                                 set: { if !$0 { presentation.pendingDeletion = nil } }),
                   presenting: presentation.pendingDeletion) { source in
                Button("删除", role: .destructive) { CustomSourceStore.shared.remove(source.id) }
                Button("取消", role: .cancel) {}
            } message: { source in
                Text("将删除「\(source.name)」，之后需要重新导入才能使用。")
            }
    }
}
