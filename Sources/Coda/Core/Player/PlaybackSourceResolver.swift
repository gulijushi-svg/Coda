import Foundation

/// Why a track cannot play, in words the listener can act on.
struct PlaybackFailure: Equatable, Sendable {
    let platform: String
    /// What the track's own platform answered.
    var official: String?
    var sources: [UnblockResolver.Failure] = []

    /// The song and each thing that was tried, one per line.
    func message(for track: Track) -> String {
        ([String(localized: "《\(track.name)》无法播放")] + lines).joined(separator: "\n")
    }

    var lines: [String] {
        var lines: [String] = []
        if let official { lines.append(Self.line(platform, official)) }
        if let custom = sources.first(where: { $0.source.isImported }) {
            lines.append(Self.line(custom.source.displayName, custom.reason))
        }
        // Platforms that failed the same way share a line.
        var grouped: [(reason: String, names: [String])] = []
        for failure in sources where !failure.source.isImported {
            if let index = grouped.firstIndex(where: { $0.reason == failure.reason }) {
                grouped[index].names.append(failure.source.displayName)
            } else {
                grouped.append((failure.reason, [failure.source.displayName]))
            }
        }
        lines += grouped.map { Self.line($0.names.joined(separator: "、"), $0.reason) }
        return lines
    }

    private static func line(_ name: String, _ reason: String) -> String {
        // Platform errors often open with the platform's own name.
        reason.hasPrefix(name) ? reason : "\(name)：\(reason)"
    }

    static func describe(_ error: Error) -> String {
        let error = ConnectivityFailure.unwrapped(error)
        if error is CancellationError { return String(localized: "请求被取消") }
        let value = error as NSError
        guard value.domain == NSURLErrorDomain else { return error.localizedDescription }
        switch value.code {
        case NSURLErrorTimedOut: return String(localized: "连接超时")
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            return String(localized: "没有网络连接")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed: return String(localized: "找不到服务器（域名解析失败）")
        case NSURLErrorCannotConnectToHost: return String(localized: "无法连接服务器")
        case NSURLErrorNetworkConnectionLost: return String(localized: "网络连接中断")
        case NSURLErrorCancelled: return String(localized: "请求被取消")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid:
            return String(localized: "服务器证书无效")
        case NSURLErrorBadServerResponse: return String(localized: "服务器响应异常")
        default: return value.localizedDescription
        }
    }
}

/// NetEase answers a refused song with a code and the song's fee type.
enum NeteaseRefusal {
    static func describe(code: Int?, fee: Int) -> String {
        switch fee {
        case 1: return String(localized: "VIP 专属，当前账号没有播放权限")
        case 4: return String(localized: "付费专辑，需要购买")
        default: break
        }
        switch code {
        case 404, -110, -105: return String(localized: "无版权或已下架")
        case 301: return String(localized: "需要登录")
        case let code? where code != 200: return String(localized: "播放请求被拒绝（\(code)）")
        default: return String(localized: "没有返回播放地址")
        }
    }
}

/// The one way every platform's track turns into something playable, on both
/// iOS and macOS: the track's own platform, then imported sources and the
/// other platforms, then the platform's preview. Every step that fails leaves
/// a reason.
@MainActor
enum PlaybackSourceResolver {
    struct Official {
        var data: SongURLData?
        var error: Error?

        var isConnectivityFailure: Bool { error.map(ConnectivityFailure.matches) ?? false }
    }

    struct Resolution {
        var url: URL?
        /// The platform's answer, when its stream is the one to play.
        var data: SongURLData?
        var unblock: ResolvedAudioSource?
        var attemptedSources: Set<AudioSourceID> = []
        var failure: PlaybackFailure

        var isTrial: Bool { unblock == nil && data?.freeTrialInfo != nil }
    }

    /// Asks the track's own platform.
    static func official(_ track: Track) async -> Official {
        let settings = SettingsManager.shared
        // Qishui follows its own gear from the player sheet （自动 = 极高）,
        // not the unified expected-quality preference.
        let isQishui = track.platformSong?.source == .qishui
        do {
            return Official(data: try await NeteaseAPI.preferredSongURL(
                id: track.id,
                quality: isQishui ? settings.qishuiGear.audioQuality : settings.preferredOfficialQuality,
                alwaysHighest: isQishui ? false : settings.wantsHighestAvailable,
                preferAtmos: isQishui ? false : settings.preferAtmos))
        } catch {
            return Official(error: error)
        }
    }

    /// Custom build: by default （自动） official platform streams are
    /// removed from playback, except Qishui, whose own catalog the imported
    /// sources cannot search (they match by name on NetEase/QQ/Kugou and
    /// miss Qishui-only songs). 设置 → 音源与音质 can switch to 官方
    /// (own platform, then other platforms) or 第三方 (imported only),
    /// and turn the cross-platform match off.
    static func resolve(_ track: Track, official known: Official? = nil,
                        excluding excluded: Set<AudioSourceID> = [],
                        purpose: UnblockResolver.Purpose = .playback) async -> Resolution {
        if purpose == .playback, excluded.isEmpty, known == nil, let hit = cached(track) {
            cachedResolutions[track.id] = nil
            return hit
        }
        let resolution = await resolveUncached(track, official: known, excluding: excluded, purpose: purpose)
        if purpose == .playback { store(resolution, for: track) }
        return resolution
    }

    private static func resolveUncached(_ track: Track, official known: Official? = nil,
                                        excluding excluded: Set<AudioSourceID> = [],
                                        purpose: UnblockResolver.Purpose = .playback) async -> Resolution {
        let settings = SettingsManager.shared
        let preference = settings.sourcePreference
        let isQishui = track.platformSong?.source == .qishui

        // 官方：the track's own platform first; on failure, other platforms'
        // official streams when cross-platform fallback is on. Imported
        // sources are never asked.
        // 自动 (the default, unchanged) and 汽水 in 自动：Qishui keeps its
        // native stream, everything else races imported + other platforms.
        // 第三方：imported sources only, Qishui included.
        if preference == .official || (preference == .auto && isQishui) {
            let official: Official
            if let known { official = known } else { official = await Self.official(track) }
            let url = official.data?.url.flatMap { track.playbackURL($0) }
            var failure = PlaybackFailure(platform: platformName(track),
                                          official: reason(official, url: url, track: track))
            if let url, official.data?.freeTrialInfo == nil {
                return Resolution(url: url, data: official.data, failure: failure)
            }
            if settings.crossPlatformFallback {
                let replacement = await importedThenPlatforms(track, excluding: excluded, purpose: purpose,
                                                              includeImported: preference == .auto)
                failure.sources = replacement.failures
                if let source = replacement.source {
                    return Resolution(url: source.url, unblock: source,
                                      attemptedSources: replacement.attemptedSources, failure: failure)
                }
                return Resolution(url: url, data: url == nil ? nil : official.data,
                                  attemptedSources: replacement.attemptedSources, failure: failure)
            }
            return Resolution(url: url, data: url == nil ? nil : official.data, failure: failure)
        }
        var failure = PlaybackFailure(platform: platformName(track), official: nil)
        let replacement = await importedThenPlatforms(
            track, excluding: excluded, purpose: purpose,
            includePlatforms: preference == .auto && settings.crossPlatformFallback)
        failure.sources = replacement.failures
        if let source = replacement.source {
            return Resolution(url: source.url, unblock: source,
                              attemptedSources: replacement.attemptedSources, failure: failure)
        }
        // 第三方 with nothing from the scripts, or Apple Music with no full-length
        // cross-platform/script match: an official preview is still better than
        // silence, matching the Qishui fallback.
        let isAppleMusic = track.platformSong?.source == .appleMusic
        if (preference == .thirdParty && isQishui) || isAppleMusic {
            let official: Official
            if let known { official = known } else { official = await Self.official(track) }
            if let url = official.data?.url.flatMap({ track.playbackURL($0) }) {
                failure.official = reason(official, url: url, track: track)
                return Resolution(url: url, data: official.data,
                                  attemptedSources: replacement.attemptedSources, failure: failure)
            }
        }
        return Resolution(url: nil, data: nil,
                          attemptedSources: replacement.attemptedSources, failure: failure)
    }

    /// Imported sources and the other platforms look at the same time
    /// (Qishui still last). Imported sources keep a short head start: one
    /// that answers within the window wins, but a slow script no longer
    /// blocks a ready platform stream for its whole timeout — that wait
    /// was the long pause on every track switch. The listener asked for
    /// no failure notice, just playback.
    private static func importedThenPlatforms(_ track: Track, excluding excluded: Set<AudioSourceID>,
                                              purpose: UnblockResolver.Purpose,
                                              includeImported: Bool = true,
                                              includePlatforms: Bool = true) async -> UnblockResolver.Resolution {
        let settings = SettingsManager.shared
        return await UnblockResolver.resolve(
            track, quality: settings.preferredOfficialQuality,
            excluding: excluded, purpose: purpose,
            includeImported: includeImported, includePlatforms: includePlatforms,
            thirdPartyQuality: settings.preferredThirdPartyQuality,
            preferenceWindow: 4)
    }

    // MARK: - Next-track prefetch

    /// Resolved streams kept briefly so switching to the next track (or
    /// back) does not repeat the whole source lookup. Stream URLs expire,
    /// so entries live minutes, not hours.
    private static var cachedResolutions: [Int: (resolution: Resolution, quality: String, date: Date)] = [:]

    /// Everything that changes which stream a track resolves to; a cached
    /// answer is only reused while all of it still matches.
    private static var resolutionKey: String {
        let settings = SettingsManager.shared
        return [settings.sourcePreference.rawValue,
                settings.crossPlatformFallback ? "cross" : "own",
                settings.preferredOfficialQuality.rawValue,
                settings.preferredThirdPartyQuality.rawValue,
                settings.wantsHighestAvailable ? "highest" : "expected",
                settings.preferAtmos ? "atmos" : "stereo",
                settings.qishuiGear.rawValue].joined(separator: "|")
    }
    private static var prefetching: Set<Int> = []

    private static func cached(_ track: Track) -> Resolution? {
        guard let entry = cachedResolutions[track.id],
              entry.quality == resolutionKey,
              Date().timeIntervalSince(entry.date) < 8 * 60 else { return nil }
        return entry.resolution
    }

    private static func store(_ resolution: Resolution, for track: Track) {
        guard resolution.url != nil else { return }
        if cachedResolutions.count > 20 {
            cachedResolutions = cachedResolutions.filter { Date().timeIntervalSince($0.value.date) < 8 * 60 }
        }
        cachedResolutions[track.id] = (resolution, resolutionKey, Date())
    }

    /// Whether a track should play directly via `AppleMusicWebPlayer` (persistent hidden
    /// `WKWebView` + MusicKit JS v3) instead of HTTP/preview or cross-platform resolution.
    nonisolated static func shouldUseAppleMusicWebPlayer(
        provider: MusicProvider,
        isAppleMusicSignedIn: Bool,
        sourcePreference: PlaybackSourcePreference,
        hasEnabledCustomSources: Bool = false
    ) -> Bool {
        guard provider == .appleMusic, isAppleMusicSignedIn else { return false }
        return sourcePreference != .thirdParty || !hasEnabledCustomSources
    }

    /// Resolve the likely next track while the current one plays, so the
    /// switch only has to open the stream. Delayed a little so it does
    /// not compete with the current track's first buffering.
    static func prefetch(_ track: Track) {
        if shouldUseAppleMusicWebPlayer(
            provider: track.provider,
            isAppleMusicSignedIn: AppleMusicAuth.shared.isLoggedIn,
            sourcePreference: SettingsManager.shared.sourcePreference,
            hasEnabledCustomSources: !CustomSourceStore.shared.enabledSources.isEmpty
        ) {
            AppleMusicWebPlayer.shared.warmUpIfSignedIn()
            return
        }
        guard cached(track) == nil, !prefetching.contains(track.id) else { return }
        prefetching.insert(track.id)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            let resolution = await resolve(track, purpose: .prefetch)
            prefetching.remove(track.id)
            store(resolution, for: track)
        }
    }

    static func platformName(_ track: Track) -> String {
        (track.platformSong.flatMap { MusicProvider(rawValue: $0.source.rawValue) } ?? .netease).name
    }

    private static func reason(_ official: Official, url: URL?, track: Track) -> String? {
        if let error = official.error { return PlaybackFailure.describe(error) }
        if official.data?.freeTrialInfo != nil { return String(localized: "仅提供试听片段") }
        guard url == nil else { return nil }
        if let reason = track.playability(privilege: nil, isLoggedIn: AccountStore.shared.isLoggedIn,
                                          vipType: AccountStore.shared.vipType).reason { return reason }
        if track.platformSong == nil {
            return NeteaseRefusal.describe(code: official.data?.code, fee: official.data?.fee ?? 0)
        }
        return String(localized: "没有返回播放地址")
    }
}
