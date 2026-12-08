import Network
import SwiftUI
#if os(iOS)
import AVFoundation
#endif

enum AudioQuality: String, CaseIterable, Identifiable {
    case standard
    case higher
    case exhigh
    case lossless
    case hires
    case jyeffect
    case sky
    case jymaster

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return "Hi-Res"
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "沉浸环绕声")
        case .jymaster: return String(localized: "超清母带")
        }
    }

    var badge: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return String(localized: "高解析")
        case .jyeffect: return String(localized: "高清臻音")
        case .sky: return String(localized: "沉浸环绕声")
        case .jymaster: return String(localized: "超清母带")
        }
    }
}

/// Downloads come from custom sources, which offer only the unified tiers.
enum DownloadQuality: String, CaseIterable, Identifiable {
    case followPlayback
    case standard
    case exhigh
    case lossless
    case hires

    var id: String { rawValue }

    /// Nil follows the playback preference.
    var fixedQuality: AudioQuality? {
        switch self {
        case .followPlayback: return nil
        case .standard: return .standard
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        }
    }

    var displayName: String {
        fixedQuality.map { AudioQualityOption.unifiedTitle(quality: $0) } ?? String(localized: "跟随播放音质")
    }

    static var fixedChoices: [DownloadQuality] { allCases.filter { $0 != .followPlayback } }
}

enum AppAppearance: String, CaseIterable, Identifiable {
    case auto, light, dark

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "跟随系统")
        case .light: return String(localized: "浅色")
        case .dark: return String(localized: "深色")
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .auto: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

/// What to show above Japanese lyrics.
enum LyricsAnnotation: String, CaseIterable, Identifiable {
    case off
    case romaji
    case furigana

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: return String(localized: "关闭")
        case .romaji: return String(localized: "罗马音")
        case .furigana: return String(localized: "汉字读音")
        }
    }
}


/// Which streams playback may use. `auto` is the long-standing behaviour:
/// imported sources and the other platforms race (Qishui keeps its own
/// native stream first); the track's own official stream is not used.
enum PlaybackSourcePreference: String, CaseIterable, Identifiable {
    case auto
    case official
    case thirdParty

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .auto: return String(localized: "自动")
        case .official: return String(localized: "官方")
        case .thirdParty: return String(localized: "第三方")
        }
    }

    var detail: String {
        switch self {
        case .auto: return String(localized: "优先使用已启用的第三方音源，播不了时自动找其它平台的同一首歌")
        case .official: return String(localized: "只使用各平台官方播放地址")
        case .thirdParty: return String(localized: "只使用已启用的第三方音源")
        }
    }
}

/// The tiers imported (LX) sources serve, spelled the way Beans spells them.
enum ThirdPartyQuality: String, CaseIterable, Identifiable {
    case k128 = "128k"
    case k320 = "320k"
    case flac
    case flac24 = "flac24bit"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .k128: return "128k"
        case .k320: return "320k"
        case .flac: return String(localized: "无损 FLAC")
        case .flac24: return String(localized: "FLAC 24 位")
        }
    }

    /// The unified tier the resolver asks imported sources for.
    var audioQuality: AudioQuality {
        switch self {
        case .k128: return .standard
        case .k320: return .exhigh
        case .flac: return .lossless
        case .flac24: return .hires
        }
    }

    init(_ quality: AudioQuality) {
        switch quality {
        case .standard: self = .k128
        case .higher, .exhigh: self = .k320
        case .lossless: self = .flac
        case .hires, .jyeffect, .sky, .jymaster: self = .flac24
        }
    }
}

/// One stop of the 音源优选 期望音质 slider, spelled the way the official
/// page spells it. 母带 asks for the master tier and only downgrades when
/// it cannot be found; 最高 asks for the highest tier a source can serve.
enum ExpectedQuality: String, CaseIterable, Identifiable {
    case standard, higher, exhigh, lossless, hires, master, highest

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .standard: return String(localized: "标准")
        case .higher: return String(localized: "较高")
        case .exhigh: return String(localized: "极高")
        case .lossless: return String(localized: "无损")
        case .hires: return "Hi-Res"
        case .master: return String(localized: "母带")
        case .highest: return String(localized: "最高")
        }
    }

    /// The unified tier official streams are asked for at this stop.
    var audioQuality: AudioQuality {
        switch self {
        case .standard: return .standard
        case .higher: return .higher
        case .exhigh: return .exhigh
        case .lossless: return .lossless
        case .hires: return .hires
        case .master, .highest: return .jymaster
        }
    }

    init(_ quality: AudioQuality) {
        switch quality {
        case .standard: self = .standard
        case .higher: self = .higher
        case .exhigh: self = .exhigh
        case .lossless: self = .lossless
        case .hires, .jyeffect, .sky: self = .hires
        case .jymaster: self = .master
        }
    }
}

/// The Qishui quality gear picked in the player sheet, spelled the way
/// YinDuo/Qishui spell the tiers. `auto` is 自动选择： 极高 for the fastest
/// start. A named gear asks for that tier; playback takes it when the
/// song serves it, else the highest tier below it.
enum QishuiGear: String, CaseIterable, Identifiable {
    case auto, sky, jymaster, hires, jyeffect, lossless, exhigh, higher, standard

    var id: String { rawValue }

    /// The tier cap handed to Qishui playback resolution.
    var audioQuality: AudioQuality {
        switch self {
        case .auto, .exhigh: return .exhigh
        case .sky: return .sky
        case .jymaster: return .jymaster
        case .hires: return .hires
        case .jyeffect: return .jyeffect
        case .lossless: return .lossless
        case .higher: return .higher
        case .standard: return .standard
        }
    }

    init(_ quality: AudioQuality) {
        switch quality {
        case .sky: self = .sky
        case .jymaster: self = .jymaster
        case .hires: self = .hires
        case .jyeffect: self = .jyeffect
        case .lossless: self = .lossless
        case .exhigh: self = .exhigh
        case .higher: self = .higher
        case .standard: self = .standard
        }
    }
}

/// 音效 presets from the player sheet (YinDuo/Qishui layout). Each is an
/// internal DSP curve — there is no user EQ. `none` is the original sound.
enum AudioEffectPreset: String, CaseIterable, Identifiable {
    case none, intelligent, surround360, bass, vocal, threeD, hifiLive, electronic, rock, vinyl

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return String(localized: "原声")
        case .intelligent: return String(localized: "智能音效")
        case .surround360: return String(localized: "360 环绕 Pro")
        case .bass: return String(localized: "超重低音")
        case .vocal: return String(localized: "清澈人声")
        case .threeD: return String(localized: "3D 音效")
        case .hifiLive: return String(localized: "HIFI 现场")
        case .electronic: return String(localized: "动感电音")
        case .rock: return String(localized: "摇滚音效")
        case .vinyl: return String(localized: "复古黑胶")
        }
    }

    var subtitle: String {
        switch self {
        case .none: return ""
        case .intelligent: return String(localized: "跟随曲风智能适配")
        case .surround360: return String(localized: "多角度超大声场体验")
        case .bass: return String(localized: "澎湃低音带来更多震撼")
        case .vocal: return String(localized: "更具穿透力的人声体验")
        case .threeD: return String(localized: "足不出户享受现场")
        case .hifiLive: return String(localized: "亲临最 high 音乐现场")
        case .electronic: return String(localized: "独具一格电子音乐风格")
        case .rock: return String(localized: "再现饱含激情音乐节奏")
        case .vinyl: return String(localized: "老唱片的温暖质感")
        }
    }

    /// Ten-band curve at 31…16k Hz, dB.
    var gains: [Float] {
        switch self {
        case .none: return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .intelligent: return [2, 2, 1, 0, 0, 0, 1, 1, 2, 2]
        case .surround360: return [3, 3, 1, 0, -1, 0, 1, 2, 3, 3]
        case .bass: return [8, 7, 5, 3, 1, 0, 0, 0, 0, 0]
        case .vocal: return [-3, -2, -1, 1, 3, 4, 4, 2, 0, -1]
        case .threeD: return [3, 2, 1, 0, -1, 0, 1, 2, 3, 3]
        case .hifiLive: return [3, 3, 2, 0, 0, 1, 2, 3, 3, 2]
        case .electronic: return [6, 5, 1, 0, -2, 1, 0, 1, 5, 6]
        case .rock: return [5, 4, 2, -1, -2, -1, 2, 4, 5, 5]
        case .vinyl: return [2, 2, 2, 1, 0, 0, -1, -3, -5, -7]
        }
    }

    var width: Float {
        switch self {
        case .surround360: return 1.6
        case .threeD: return 1.8
        case .hifiLive: return 1.3
        case .intelligent: return 1.15
        case .vocal: return 0.9
        case .vinyl: return 0.6
        default: return 1
        }
    }

    var ambience: Float {
        switch self {
        case .hifiLive: return 0.22
        case .threeD: return 0.14
        case .surround360: return 0.1
        default: return 0
        }
    }

    var saturation: Float {
        switch self {
        case .vinyl: return 0.5
        case .rock: return 0.2
        default: return 0
        }
    }
}

/// Whether the current path counts as cellular for per-network quality:
/// a cellular interface, or an expensive path such as a personal hotspot.
@MainActor
final class NetworkKindMonitor: ObservableObject {
    static let shared = NetworkKindMonitor()

    @Published private(set) var isCellular = false
    private let monitor = NWPathMonitor()

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let cellular = path.usesInterfaceType(.cellular) || path.isExpensive
            Task { @MainActor in self?.isCellular = cellular }
        }
        monitor.start(queue: DispatchQueue(label: "wow.caicai.coda.network-kind"))
    }
}

@MainActor
final class SettingsManager: ObservableObject {
    static let shared = SettingsManager()

    /// Internal rather than private: `AudioCache` reads its own limit straight
    /// from `UserDefaults` before any settings object exists, and must spell
    /// the key the same way.
    enum Keys {
        static let quality = "settings.audioQuality"
        static let highestQuality = "settings.alwaysHighestAudioQuality"
        static let autoPreferSource = "settings.autoPreferSource"
        static let sourcePreference = "settings.playbackSourcePreference"
        static let crossPlatformFallback = "settings.crossPlatformFallback"
        static let qualityByNetwork = "settings.qualityByNetwork"
        static let wifiOfficialQuality = "settings.wifiOfficialQuality"
        static let cellularOfficialQuality = "settings.cellularOfficialQuality"
        static let wifiThirdPartyQuality = "settings.wifiThirdPartyQuality"
        static let cellularThirdPartyQuality = "settings.cellularThirdPartyQuality"
        static let wifiHighestQuality = "settings.wifiHighestQuality"
        static let cellularHighestQuality = "settings.cellularHighestQuality"
        static let preferAtmos = "settings.preferAtmos"
        static let qishuiGear = "settings.qishuiGear"
        static let audioEffect = "settings.audioEffect"
        static let speakerEnhancement = "settings.speakerEnhancement"
        static let downloadQuality = "settings.downloadQuality"
        static let appearance = "settings.appearance"
        static let showTranslation = "settings.showLyricsTranslation"
        static let showRomaji = "settings.showLyricsRomaji"  // migrated to `annotation`
        static let annotation = "settings.lyricsAnnotation"
        static let verbatimLyrics = "settings.verbatimLyrics"
        static let volume = "settings.volume"
        static let fmMode = "settings.fmMode"
        /// Gray-track unblocking is always on; these settings were removed.
        static let legacyUnblock = ["settings.enableUnblock", "settings.enabledUnblockSources"]
        static let autoCheckUpdates = "settings.autoCheckUpdates"
        static let desktopLyrics = "settings.showDesktopLyrics"
        #if os(macOS)
        static let automix = "settings.automixEnabled"
        static let automixTransitions = "settings.automixTransitions"
        static let automixOrder = "settings.automixOrder"
        static let loudnessCompensation = "settings.loudnessCompensation"
        static let audioCacheLimit = "settings.audioCacheLimit"
        static let outputDevice = "settings.outputDeviceUID"
        #endif
        #if os(iOS)
        static let keepNowPlayingAwake = "settings.keepNowPlayingAwake"
        static let mixWithOtherApps = "settings.mixWithOtherApps"
        static let shakeToRotate = "settings.shakeToRotate"
        #endif
        static let desktopLyricsCentered = "settings.desktopLyricsCentered"
        static let mainWindowAmbientBackground = "settings.showMainWindowAmbientBackground"
        static let mainWindowAmbientBackgroundIntensity = "settings.mainWindowAmbientBackgroundIntensity"
        static let enableAudioCache = "settings.enableAudioCache"
        static let audioCacheSizeMB = "settings.audioCacheSizeMB"
        static let audioCacheAutomatic = "settings.audioCacheAutomatic"
    }

    @Published var audioQuality: AudioQuality {
        didSet { UserDefaults.standard.set(audioQuality.rawValue, forKey: Keys.quality) }
    }

    @Published var alwaysHighestAudioQuality: Bool {
        didSet { UserDefaults.standard.set(alwaysHighestAudioQuality, forKey: Keys.highestQuality) }
    }

    /// 自动 / 官方 / 第三方；see `PlaybackSourcePreference`.
    @Published var sourcePreference: PlaybackSourcePreference {
        didSet { UserDefaults.standard.set(sourcePreference.rawValue, forKey: Keys.sourcePreference) }
    }

    /// On failure, match the same song on other platforms.
    @Published var crossPlatformFallback: Bool {
        didSet { UserDefaults.standard.set(crossPlatformFallback, forKey: Keys.crossPlatformFallback) }
    }

    /// Pick quality separately for Wi-Fi and cellular.
    @Published var qualityByNetwork: Bool {
        didSet { UserDefaults.standard.set(qualityByNetwork, forKey: Keys.qualityByNetwork) }
    }

    @Published var wifiOfficialQuality: AudioQuality {
        didSet { UserDefaults.standard.set(wifiOfficialQuality.rawValue, forKey: Keys.wifiOfficialQuality) }
    }

    @Published var cellularOfficialQuality: AudioQuality {
        didSet { UserDefaults.standard.set(cellularOfficialQuality.rawValue, forKey: Keys.cellularOfficialQuality) }
    }

    @Published var wifiThirdPartyQuality: ThirdPartyQuality {
        didSet { UserDefaults.standard.set(wifiThirdPartyQuality.rawValue, forKey: Keys.wifiThirdPartyQuality) }
    }

    @Published var cellularThirdPartyQuality: ThirdPartyQuality {
        didSet { UserDefaults.standard.set(cellularThirdPartyQuality.rawValue, forKey: Keys.cellularThirdPartyQuality) }
    }

    /// The 最高 stop of the 期望音质 slider, per network; the other stops
    /// live in the official-quality buckets above （母带 is `.jymaster`).
    @Published var wifiHighestQuality: Bool {
        didSet { UserDefaults.standard.set(wifiHighestQuality, forKey: Keys.wifiHighestQuality) }
    }

    @Published var cellularHighestQuality: Bool {
        didSet { UserDefaults.standard.set(cellularHighestQuality, forKey: Keys.cellularHighestQuality) }
    }

    /// 优先全景声： look for a Dolby Atmos （沉浸环绕声） version first and
    /// fall back to the expected quality when there is none.
    @Published var preferAtmos: Bool {
        didSet { UserDefaults.standard.set(preferAtmos, forKey: Keys.preferAtmos) }
    }

    /// Qishui-only quality gear from the player sheet; does not touch the
    /// unified official/third-party quality preferences.
    @Published var qishuiGear: QishuiGear {
        didSet { UserDefaults.standard.set(qishuiGear.rawValue, forKey: Keys.qishuiGear) }
    }

    /// 音效 preset applied by the AVPlayer DSP tap (iOS).
    @Published var audioEffect: AudioEffectPreset {
        didSet {
            UserDefaults.standard.set(audioEffect.rawValue, forKey: Keys.audioEffect)
            applyAudioEffects()
        }
    }

    /// 外放增强： high-pass + presence, only while output is the speaker.
    @Published var speakerEnhancement: Bool {
        didSet {
            UserDefaults.standard.set(speakerEnhancement, forKey: Keys.speakerEnhancement)
            applyAudioEffects()
        }
    }

    /// Push the current preset to the DSP tap. Speaker enhancement only
    /// engages on the built-in speaker route.
    func applyAudioEffects() {
        #if os(iOS)
        let onSpeaker = AVAudioSession.sharedInstance().currentRoute.outputs
            .contains { $0.portType == .builtInSpeaker }
        AudioEffectProcessor.shared.update(.init(
            gains: audioEffect.gains,
            width: audioEffect.width,
            ambience: audioEffect.ambience,
            saturation: audioEffect.saturation,
            speaker: speakerEnhancement && onSpeaker))
        #endif
    }

    var isCellularNetwork: Bool { NetworkKindMonitor.shared.isCellular }

    /// Whether the network in use sits on the slider's 最高 stop.
    var wantsHighestAvailable: Bool {
        guard qualityByNetwork else { return alwaysHighestAudioQuality }
        return isCellularNetwork ? cellularHighestQuality : wifiHighestQuality
    }

    func expectedQuality(cellular: Bool) -> ExpectedQuality {
        if cellular ? cellularHighestQuality : wifiHighestQuality { return .highest }
        return ExpectedQuality(cellular ? cellularOfficialQuality : wifiOfficialQuality)
    }

    /// One slider stop writes both buckets for its network, so the
    /// settings page capsules and the resolver agree with the slider.
    func setExpectedQuality(_ expected: ExpectedQuality, cellular: Bool) {
        qualityByNetwork = true
        if cellular {
            cellularHighestQuality = expected == .highest
            cellularOfficialQuality = expected.audioQuality
            cellularThirdPartyQuality = ThirdPartyQuality(expected.audioQuality)
        } else {
            wifiHighestQuality = expected == .highest
            wifiOfficialQuality = expected.audioQuality
            wifiThirdPartyQuality = ThirdPartyQuality(expected.audioQuality)
        }
        if cellular == isCellularNetwork {
            // Not `applyOfficialQuality`: that would clear the 最高 flag
            // just set above.
            audioQuality = expected.audioQuality
            alwaysHighestAudioQuality = false
        }
    }

    /// The official tier for the network in use (or the single preference).
    var preferredOfficialQuality: AudioQuality {
        guard qualityByNetwork else {
            return alwaysHighestAudioQuality ? .jymaster : audioQuality
        }
        // 母带 and 最高 both ask for the master tier; 最高 additionally
        // probes the tiers below it for anything higher that exists
        // (see `wantsHighestAvailable`).
        return isCellularNetwork ? cellularOfficialQuality : wifiOfficialQuality
    }

    /// The tier imported sources are asked for on the network in use.
    var preferredThirdPartyQuality: AudioQuality {
        if !qualityByNetwork, alwaysHighestAudioQuality { return .hires }
        // Without per-network quality the Wi-Fi bucket is the single
        // third-party preference (seeded from the old unified quality).
        guard qualityByNetwork else { return wifiThirdPartyQuality.audioQuality }
        return (isCellularNetwork ? cellularThirdPartyQuality : wifiThirdPartyQuality).audioQuality
    }

    var preferredPlaybackQuality: AudioQuality {
        preferredOfficialQuality
    }

    /// The player-page quality picker writes through here so a per-network
    /// choice updates the bucket for the network in use, not just the base.
    func applyOfficialQuality(_ quality: AudioQuality?, alwaysHighest: Bool) {
        alwaysHighestAudioQuality = alwaysHighest
        guard let quality else { return }
        audioQuality = quality
        if qualityByNetwork {
            if isCellularNetwork {
                cellularOfficialQuality = quality
                cellularHighestQuality = alwaysHighest
            } else {
                wifiOfficialQuality = quality
                wifiHighestQuality = alwaysHighest
            }
        }
    }

    /// Kept per device: what fits one device's storage may not fit another's.
    @Published var downloadQuality: DownloadQuality {
        didSet { UserDefaults.standard.set(downloadQuality.rawValue, forKey: Keys.downloadQuality) }
    }

    /// The level new downloads request. Following playback maps "always
    /// highest" to the best tier a custom source can serve.
    var preferredDownloadQuality: AudioQuality {
        if let fixed = downloadQuality.fixedQuality { return fixed }
        return preferredThirdPartyQuality
    }

    static let audioCacheSizeRangeMB = 100...10_000
    static let audioCacheSizeStepMB = 100

    /// Use locally stored audio files before resolving a remote source and
    /// retain completed remote playback for future requests.
    /// Compares the platform's stream with the custom sources whenever a
    /// song starts, and moves to a custom source that serves a higher tier.
    @Published var autoPreferSource: Bool {
        didSet { UserDefaults.standard.set(autoPreferSource, forKey: Keys.autoPreferSource) }
    }

    @Published var enableAudioCache: Bool {
        didSet { UserDefaults.standard.set(enableAudioCache, forKey: Keys.enableAudioCache) }
    }

    /// Size the song cache from the device's free space instead of
    /// `audioCacheSizeMB`; see `AutomaticCacheLimit`.
    @Published var audioCacheAutomatic: Bool {
        didSet { UserDefaults.standard.set(audioCacheAutomatic, forKey: Keys.audioCacheAutomatic) }
    }

    static func normalizedAudioCacheSizeMB(_ value: Int) -> Int {
        let boundedValue = min(
            max(value, audioCacheSizeRangeMB.lowerBound),
            audioCacheSizeRangeMB.upperBound
        )
        let distanceFromLowerBound = boundedValue - audioCacheSizeRangeMB.lowerBound
        return audioCacheSizeRangeMB.lowerBound
            + Int((Double(distanceFromLowerBound) / Double(audioCacheSizeStepMB)).rounded())
                * audioCacheSizeStepMB
    }

    @Published var audioCacheSizeMB: Int {
        didSet {
            let normalizedValue = Self.normalizedAudioCacheSizeMB(audioCacheSizeMB)
            guard normalizedValue == audioCacheSizeMB else {
                audioCacheSizeMB = normalizedValue
                return
            }
            UserDefaults.standard.set(audioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        }
    }

    /// Light, dark, or following the system. Per device: never taken from sync.
    @Published var appearance: AppAppearance {
        didSet { UserDefaults.standard.set(appearance.rawValue, forKey: Keys.appearance) }
    }


    @Published var showLyricsTranslation: Bool {
        didSet { UserDefaults.standard.set(showLyricsTranslation, forKey: Keys.showTranslation) }
    }

    /// Update checks/prompts are disabled entirely; kept only for stored-value compatibility.
    @Published var autoCheckUpdates: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckUpdates, forKey: Keys.autoCheckUpdates)
            #if os(macOS)
            UpdaterManager.shared.setAutomaticChecks(autoCheckUpdates)
            #endif
        }
    }

    /// Reading shown for Japanese lyrics: a romaji line above, furigana over
    /// the kanji, or nothing.
    @Published var lyricsAnnotation: LyricsAnnotation {
        didSet { UserDefaults.standard.set(lyricsAnnotation.rawValue, forKey: Keys.annotation) }
    }

    /// Karaoke-style word-by-word highlighting when the song has verbatim
    /// (yrc) lyrics; falls back to line highlighting when it doesn't.
    @Published private(set) var verbatimLyrics = true

    /// Floating desktop lyrics window (LyricsX-style).
    @Published var showDesktopLyrics: Bool {
        didSet { UserDefaults.standard.set(showDesktopLyrics, forKey: Keys.desktopLyrics) }
    }
    #if os(macOS)

    /// The AutoMix master switch. Off means no per-track analysis at all, and
    /// every sub-setting below is inert. Opt-in: AutoMix costs CPU (analysis),
    /// sometimes network (the order's candidates),
    /// so it does not turn itself on. macOS-only for now (spec §7).
    @Published var automixEnabled: Bool {
        didSet { UserDefaults.standard.set(automixEnabled, forKey: Keys.automix) }
    }

    /// Beat-matched / crossfaded hand-overs between queue tracks. Off still
    /// gives gapless playback, and off is *only* a statement about the seam:
    /// analysis still runs when another sub-setting below wants it.
    @Published var automixTransitionsEnabled: Bool {
        didSet {
            UserDefaults.standard.set(automixTransitionsEnabled,
                                      forKey: Keys.automixTransitions)
        }
    }

    /// The `.autoMix` queue order — reorder the queue by how well the seams
    /// come out. It scores candidates, which means downloading tracks the
    /// listener has not asked for yet, so it is off by default even under an
    /// AutoMix that is on.
    @Published var automixOrderEnabled: Bool {
        didSet { UserDefaults.standard.set(automixOrderEnabled, forKey: Keys.automixOrder) }
    }

    /// Even out mastering loudness differences between songs, so the next
    /// track does not arrive several dB louder. Needs AutoMix's per-track
    /// analysis, so it is inert while AutoMix is off.
    @Published var loudnessCompensationEnabled: Bool {
        didSet {
            UserDefaults.standard.set(loudnessCompensationEnabled,
                                      forKey: Keys.loudnessCompensation)
        }
    }

    /// Audio cache LRU limit in bytes; 0 = unlimited. AudioCache reads the
    /// same defaults key at startup and receives changes from here.
    @Published var audioCacheLimit: Int64 {
        didSet {
            UserDefaults.standard.set(audioCacheLimit, forKey: Keys.audioCacheLimit)
            Task { await EngineAudioCache.shared.setLimitBytes(audioCacheLimit) }
        }
    }

    /// CoreAudio UID of the chosen output device; "" follows the system
    /// default. UID rather than the numeric AudioDeviceID, which is not
    /// stable across launches. Written by `AudioOutputController`.
    @Published var outputDeviceUID: String {
        didSet { UserDefaults.standard.set(outputDeviceUID, forKey: Keys.outputDevice) }
    }
    #endif

    #if os(iOS)
    /// Keep the screen from auto-locking while the now-playing page is shown.
    @Published var keepNowPlayingAwake: Bool {
        didSet { UserDefaults.standard.set(keepNowPlayingAwake, forKey: Keys.keepNowPlayingAwake) }
    }

    /// Play alongside other apps' audio. The system does not treat a mixable
    /// app as the Now Playing app, so the lock screen and CarPlay lose the song.
    @Published var mixWithOtherApps: Bool {
        didSet { UserDefaults.standard.set(mixWithOtherApps, forKey: Keys.mixWithOtherApps) }
    }

    /// Shake the device to flip between portrait and landscape, even with
    /// the system orientation lock on.
    @Published var shakeToRotate: Bool {
        didSet { UserDefaults.standard.set(shakeToRotate, forKey: Keys.shakeToRotate) }
    }
    #endif

    /// Lock the desktop-lyrics capsule to the horizontal centre of the screen
    /// instead of the free-drag position (#48).
    @Published var desktopLyricsCentered: Bool {
        didSet { UserDefaults.standard.set(desktopLyricsCentered, forKey: Keys.desktopLyricsCentered) }
    }

    static let mainWindowAmbientBackgroundIntensityRange = 0.5...1.5

    #if os(macOS)
    /// Default song-cache ceiling, shared with `AudioCache` so the two cannot
    /// disagree about what "unset" means.
    nonisolated static let defaultAudioCacheLimit: Int64 = 2_147_483_648  // 2 GB
    #endif

    /// Retained for compatibility with existing views and older sync records.
    @Published private(set) var showMainWindowAmbientBackground = false

    /// Multiplier applied to the main interface's artwork tint.
    @Published var mainWindowAmbientBackgroundIntensity: Double {
        didSet {
            UserDefaults.standard.set(
                mainWindowAmbientBackgroundIntensity,
                forKey: Keys.mainWindowAmbientBackgroundIntensity
            )
        }
    }
    private init() {
        let defaults = UserDefaults.standard
        let storedQuality = defaults.string(forKey: Keys.quality).flatMap(AudioQuality.init) ?? .exhigh
        audioQuality = storedQuality
        alwaysHighestAudioQuality = defaults.bool(forKey: Keys.highestQuality)
        sourcePreference = defaults.string(forKey: Keys.sourcePreference)
            .flatMap(PlaybackSourcePreference.init) ?? .auto
        crossPlatformFallback = defaults.object(forKey: Keys.crossPlatformFallback) as? Bool ?? true
        qualityByNetwork = defaults.bool(forKey: Keys.qualityByNetwork)
        // Seeded from the single preference, so turning per-network on
        // changes nothing until a capsule is tapped.
        wifiOfficialQuality = defaults.string(forKey: Keys.wifiOfficialQuality)
            .flatMap(AudioQuality.init) ?? storedQuality
        cellularOfficialQuality = defaults.string(forKey: Keys.cellularOfficialQuality)
            .flatMap(AudioQuality.init) ?? storedQuality
        wifiThirdPartyQuality = defaults.string(forKey: Keys.wifiThirdPartyQuality)
            .flatMap(ThirdPartyQuality.init) ?? ThirdPartyQuality(storedQuality)
        cellularThirdPartyQuality = defaults.string(forKey: Keys.cellularThirdPartyQuality)
            .flatMap(ThirdPartyQuality.init) ?? ThirdPartyQuality(storedQuality)
        wifiHighestQuality = defaults.bool(forKey: Keys.wifiHighestQuality)
        cellularHighestQuality = defaults.bool(forKey: Keys.cellularHighestQuality)
        preferAtmos = defaults.bool(forKey: Keys.preferAtmos)
        qishuiGear = defaults.string(forKey: Keys.qishuiGear).flatMap(QishuiGear.init) ?? .auto
        audioEffect = defaults.string(forKey: Keys.audioEffect)
            .flatMap(AudioEffectPreset.init) ?? .none
        speakerEnhancement = defaults.bool(forKey: Keys.speakerEnhancement)
        _ = NetworkKindMonitor.shared
        autoPreferSource = defaults.bool(forKey: Keys.autoPreferSource)
        downloadQuality = defaults.string(forKey: Keys.downloadQuality).flatMap(DownloadQuality.init) ?? .followPlayback
        enableAudioCache = defaults.object(forKey: Keys.enableAudioCache) as? Bool ?? true
        // A size somebody chose stays chosen; the untouched default becomes automatic.
        audioCacheAutomatic = defaults.object(forKey: Keys.audioCacheAutomatic) as? Bool
            ?? (defaults.object(forKey: Keys.audioCacheSizeMB) as? Int).map { $0 == AudioCache.defaultMaximumSizeMB } ?? true
        let storedAudioCacheSizeMB = defaults.object(forKey: Keys.audioCacheSizeMB) as? Int
            ?? AudioCache.defaultMaximumSizeMB
        let normalizedAudioCacheSizeMB = Self.normalizedAudioCacheSizeMB(storedAudioCacheSizeMB)
        audioCacheSizeMB = normalizedAudioCacheSizeMB
        defaults.set(normalizedAudioCacheSizeMB, forKey: Keys.audioCacheSizeMB)
        appearance = defaults.string(forKey: Keys.appearance).flatMap(AppAppearance.init) ?? .auto
        defaults.removeObject(forKey: "settings.nowPlayingMode")
        showLyricsTranslation = defaults.object(forKey: Keys.showTranslation) as? Bool ?? true
        // Carry over the old on/off romaji toggle for anyone who had it on.
        let storedAnnotation = defaults.string(forKey: Keys.annotation).flatMap(LyricsAnnotation.init)
            ?? (defaults.bool(forKey: Keys.showRomaji) ? .romaji : .off)
        // Furigana no longer has a settings entry; keep only the romaji toggle.
        let annotation = storedAnnotation == .furigana ? LyricsAnnotation.off : storedAnnotation
        lyricsAnnotation = annotation
        defaults.set(annotation.rawValue, forKey: Keys.annotation)
        defaults.set(true, forKey: Keys.verbatimLyrics)
        Keys.legacyUnblock.forEach(defaults.removeObject(forKey:))
        autoCheckUpdates = false
        defaults.set(false, forKey: Keys.autoCheckUpdates)
        showDesktopLyrics = defaults.object(forKey: Keys.desktopLyrics) as? Bool ?? false
        #if os(macOS)
        automixEnabled = defaults.object(forKey: Keys.automix) as? Bool ?? false
        automixTransitionsEnabled =
            defaults.object(forKey: Keys.automixTransitions) as? Bool ?? true
        automixOrderEnabled = defaults.object(forKey: Keys.automixOrder) as? Bool ?? false
        loudnessCompensationEnabled =
            defaults.object(forKey: Keys.loudnessCompensation) as? Bool ?? true
        audioCacheLimit = (defaults.object(forKey: Keys.audioCacheLimit) as? Int64)
            ?? Self.defaultAudioCacheLimit
        outputDeviceUID = defaults.string(forKey: Keys.outputDevice) ?? ""
        #endif
        #if os(iOS)
        keepNowPlayingAwake = defaults.bool(forKey: Keys.keepNowPlayingAwake)
        mixWithOtherApps = defaults.bool(forKey: Keys.mixWithOtherApps)
        shakeToRotate = defaults.bool(forKey: Keys.shakeToRotate)
        #endif
        desktopLyricsCentered = defaults.object(forKey: Keys.desktopLyricsCentered) as? Bool ?? false
        defaults.set(false, forKey: Keys.mainWindowAmbientBackground)
        let storedAmbientBackgroundIntensity = defaults.object(
            forKey: Keys.mainWindowAmbientBackgroundIntensity
        ) as? Double ?? 1
        mainWindowAmbientBackgroundIntensity = min(
            max(storedAmbientBackgroundIntensity, Self.mainWindowAmbientBackgroundIntensityRange.lowerBound),
            Self.mainWindowAmbientBackgroundIntensityRange.upperBound
        )
        applyAudioEffects()
        #if os(iOS)
        // Speaker enhancement follows the output route.
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.applyAudioEffects() }
        }
        #endif
    }
}
