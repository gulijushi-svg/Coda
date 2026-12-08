import Foundation

/// Why a track cannot play, in words the listener can act on.
struct PlaybackFailure: Equatable, Sendable {
    let platform: String
    /// What the track's own platform answered.
    let official: String?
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
        do {
            return Official(data: try await NeteaseAPI.preferredSongURL(
                id: track.id, quality: settings.preferredPlaybackQuality,
                alwaysHighest: settings.alwaysHighestAudioQuality))
        } catch {
            return Official(error: error)
        }
    }

    /// Custom build: official platform streams are removed from playback,
    /// except Qishui, whose own catalog the imported sources cannot search
    /// (they match by name on NetEase/QQ/Kugou and miss Qishui-only songs).
    /// Other platforms: only the user's imported sources (e.g. 聆澜)
    /// resolve a playable URL; platforms still serve search, login and
    /// playlists. No fallback: a song the imported sources cannot serve
    /// does not play.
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
        if track.platformSong?.source == .qishui {
            let official: Official
            if let known { official = known } else { official = await Self.official(track) }
            let url = official.data?.url.flatMap { track.playbackURL($0) }
            var failure = PlaybackFailure(platform: platformName(track),
                                          official: reason(official, url: url, track: track))
            if let url, official.data?.freeTrialInfo == nil {
                return Resolution(url: url, data: official.data, failure: failure)
            }
            let replacement = await importedThenPlatforms(track, excluding: excluded, purpose: purpose)
            failure.sources = replacement.failures
            if let source = replacement.source {
                return Resolution(url: source.url, unblock: source,
                                  attemptedSources: replacement.attemptedSources, failure: failure)
            }
            return Resolution(url: url, data: url == nil ? nil : official.data,
                              attemptedSources: replacement.attemptedSources, failure: failure)
        }
        var failure = PlaybackFailure(platform: platformName(track), official: nil)
        let replacement = await importedThenPlatforms(track, excluding: excluded, purpose: purpose)
        failure.sources = replacement.failures
        if let source = replacement.source {
            return Resolution(url: source.url, unblock: source,
                              attemptedSources: replacement.attemptedSources, failure: failure)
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
                                              purpose: UnblockResolver.Purpose) async -> UnblockResolver.Resolution {
        await UnblockResolver.resolve(
            track, quality: SettingsManager.shared.preferredPlaybackQuality,
            excluding: excluded, purpose: purpose, preferenceWindow: 4)
    }

    // MARK: - Next-track prefetch

    /// Resolved streams kept briefly so switching to the next track (or
    /// back) does not repeat the whole source lookup. Stream URLs expire,
    /// so entries live minutes, not hours.
    private static var cachedResolutions: [Int: (resolution: Resolution, quality: AudioQuality, date: Date)] = [:]
    private static var prefetching: Set<Int> = []

    private static func cached(_ track: Track) -> Resolution? {
        guard let entry = cachedResolutions[track.id],
              entry.quality == SettingsManager.shared.preferredPlaybackQuality,
              Date().timeIntervalSince(entry.date) < 8 * 60 else { return nil }
        return entry.resolution
    }

    private static func store(_ resolution: Resolution, for track: Track) {
        guard resolution.url != nil else { return }
        if cachedResolutions.count > 20 {
            cachedResolutions = cachedResolutions.filter { Date().timeIntervalSince($0.value.date) < 8 * 60 }
        }
        cachedResolutions[track.id] = (resolution, SettingsManager.shared.preferredPlaybackQuality, Date())
    }

    /// Resolve the likely next track while the current one plays, so the
    /// switch only has to open the stream. Delayed a little so it does
    /// not compete with the current track's first buffering.
    static func prefetch(_ track: Track) {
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
