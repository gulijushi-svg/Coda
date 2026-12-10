// Hidden persistent WKWebView MusicKit JS v3 playback engine for Apple Music,
// inspired by N20xDuli/AM-Light (`src/web_am_player.rs`, MIT) and adapted natively
// for macOS 15+ and iOS/iPadOS 16+ using WebKit's built-in FairPlay Streaming DRM.
import Foundation
import WebKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// MusicKit JS v3 `MusicKit.PlaybackStates` mapping.
enum AppleMusicWebPlaybackState: Int, Equatable, Sendable {
    case none = 0
    case loading = 1
    case playing = 2
    case paused = 3
    case stopped = 4
    case ended = 5
    case seeking = 6
    case waiting = 8
    case stalled = 9
    case completed = 10

    var isPlaying: Bool { self == .playing }
    var isBuffering: Bool {
        self == .loading || self == .seeking || self == .waiting || self == .stalled
    }
    var isTerminal: Bool { self == .ended || self == .completed }

    /// Resolves `stateName` (from `MusicKit.PlaybackStates[state]`) first so enum numbering
    /// changes across MusicKit JS builds never misclassify playback state; falls back to raw code.
    static func resolve(stateName: String?, rawCode: Int?) -> Self {
        if let name = stateName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !name.isEmpty {
            switch name {
            case "none": return .none
            case "loading": return .loading
            case "playing": return .playing
            case "paused": return .paused
            case "stopped": return .stopped
            case "ended": return .ended
            case "seeking": return .seeking
            case "waiting": return .waiting
            case "stalled": return .stalled
            case "completed": return .completed
            default: break
            }
        }
        if let rawCode, let matched = Self(rawValue: rawCode) {
            return matched
        }
        return .none
    }
}

/// Snapshot reported by the `music.apple.com` MusicKit JS bridge.
struct AppleMusicWebSnapshot: Equatable, Sendable {
    let ready: Bool
    let authorized: Bool
    let storefront: String?
    let state: AppleMusicWebPlaybackState
    let position: TimeInterval
    let playbackDuration: TimeInterval
    let metadataDuration: TimeInterval
    let volume: Double
    let itemID: String?
    let error: String?
    var urlPath: String? = nil
    var hasToken: Bool = false
    var isPreviewItem: Bool = false
    var drmSupported: Bool? = nil

    var effectiveDuration: TimeInterval {
        if playbackDuration.isFinite && playbackDuration > 0 { return playbackDuration }
        if metadataDuration.isFinite && metadataDuration > 0 { return metadataDuration }
        return 0
    }
}

/// Result returned by the MusicKit JS queue/play evaluation.
struct AppleMusicWebPlayCommandResult: Equatable, Sendable {
    let ok: Bool
    let code: String?
    let error: String?
    let snapshot: AppleMusicWebSnapshot?
}

/// Errors surfaced by `AppleMusicWebPlayer`.
enum AppleMusicWebPlayerError: LocalizedError, Equatable, Sendable {
    case notSignedIn
    case notAuthorized
    case engineUnavailable(String)
    case trackUnavailable(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .notSignedIn:
            return "请先登录 Apple Music 账号后再播放完整曲目"
        case .notAuthorized:
            return "Apple Music 网页会话未授权或已过期，请在设置中重新「网页登录 Apple Music」"
        case .engineUnavailable(let detail):
            return detail.isEmpty
                ? "Apple Music 播放引擎初始化失败，请稍后重试"
                : "Apple Music 播放引擎初始化失败：\(detail)"
        case .trackUnavailable(let detail):
            return detail.isEmpty
                ? "Apple Music 当前地区暂无该曲目的可播放版权"
                : "Apple Music 无法播放该曲目：\(detail)"
        case .cancelled:
            return "播放请求已取消"
        }
    }
}

/// Anchored monotonic playback clock for smooth 30fps lyrics/scrubber sync between
/// coarser MusicKit JS time callbacks (~250–500ms).
///
/// Mirrors AM-Light's onset-calibration guard: MusicKit JS often transitions `playbackState`
/// to `.playing` while `currentPlaybackTime == 0` during FairPlay/HLS priming; holding
/// extrapolation until `position > onsetMinPosition` avoids `0:00 → 0:01 → 0:00` snapback.
struct AppleMusicWebClock: Equatable, Sendable {
    static let onsetMinPosition: TimeInterval = 0.02
    static let microJitterThreshold: TimeInterval = 0.18
    static let seekSuppressionWindow: TimeInterval = 0.85
    static let seekLandingTolerance: TimeInterval = 1.5

    private(set) var anchorPosition: TimeInterval = 0
    private(set) var anchorTimestamp: TimeInterval?
    private(set) var duration: TimeInterval = 0
    private(set) var isPlaying = false
    private(set) var isCalibrated = false
    private(set) var seekTarget: TimeInterval?
    private(set) var seekSuppressUntil: TimeInterval?

    mutating func reset(position: TimeInterval, duration: TimeInterval) {
        self.anchorPosition = max(0, position.isFinite ? position : 0)
        self.anchorTimestamp = nil
        self.duration = max(0, duration.isFinite ? duration : 0)
        self.isPlaying = false
        self.isCalibrated = self.anchorPosition > Self.onsetMinPosition
        self.seekTarget = nil
        self.seekSuppressUntil = nil
    }

    mutating func noteSeek(to target: TimeInterval, isPlaying: Bool, now: TimeInterval) {
        let clamped = Self.clamp(target, duration: duration)
        self.anchorPosition = clamped
        self.anchorTimestamp = isPlaying ? now : nil
        self.isPlaying = isPlaying
        self.isCalibrated = clamped > Self.onsetMinPosition
        self.seekTarget = clamped
        self.seekSuppressUntil = now + Self.seekSuppressionWindow
    }

    mutating func setPlaying(_ playing: Bool, now: TimeInterval) {
        let current = currentPosition(now: now)
        self.anchorPosition = current
        self.isPlaying = playing
        if playing && (isCalibrated || current > Self.onsetMinPosition) {
            self.anchorTimestamp = now
            self.isCalibrated = true
        } else {
            self.anchorTimestamp = nil
        }
    }

    mutating func applySnapshot(state: AppleMusicWebPlaybackState,
                                position: TimeInterval,
                                duration: TimeInterval,
                                now: TimeInterval) {
        if duration.isFinite, duration > 0 {
            self.duration = duration
        }
        let safePos = Self.clamp(position.isFinite ? position : 0, duration: self.duration)

        if let suppressUntil = seekSuppressUntil, let target = seekTarget {
            if now < suppressUntil {
                if abs(safePos - target) > Self.seekLandingTolerance {
                    // Ignore stale pre-seek time snapshots until MusicKit commits the seek.
                    if state != .playing && !state.isBuffering {
                        self.isPlaying = false
                        self.anchorTimestamp = nil
                    }
                    return
                }
                seekSuppressUntil = nil
                seekTarget = nil
            } else {
                seekSuppressUntil = nil
                seekTarget = nil
            }
        }

        if state == .playing {
            let startupZero = !isCalibrated && anchorPosition <= Self.onsetMinPosition && safePos <= Self.onsetMinPosition
            if startupZero {
                self.isPlaying = true
                self.anchorTimestamp = nil
                return
            }
            let projected = currentPosition(now: now)
            if isCalibrated && isPlaying && safePos < projected && (projected - safePos) <= Self.microJitterThreshold {
                // Suppress tiny backward micro-jitter from JS event coalescing.
                return
            }
            self.anchorPosition = safePos
            self.anchorTimestamp = now
            self.isCalibrated = true
            self.isPlaying = true
        } else if state.isTerminal {
            self.anchorPosition = self.duration > 0 ? max(safePos, self.duration) : safePos
            self.anchorTimestamp = nil
            self.isPlaying = false
        } else {
            if safePos > 0 || !isCalibrated {
                self.anchorPosition = safePos
            } else {
                self.anchorPosition = currentPosition(now: now)
            }
            self.anchorTimestamp = nil
            self.isPlaying = false
        }
    }

    func currentPosition(now: TimeInterval) -> TimeInterval {
        guard isPlaying, let anchorTimestamp else {
            return Self.clamp(anchorPosition, duration: duration)
        }
        let elapsed = max(0, now - anchorTimestamp)
        return Self.clamp(anchorPosition + elapsed, duration: duration)
    }

    private static func clamp(_ position: TimeInterval, duration: TimeInterval) -> TimeInterval {
        let nonNegative = max(0, position.isFinite ? position : 0)
        guard duration.isFinite, duration > 0 else { return nonNegative }
        return min(nonNegative, duration)
    }
}

/// Persistent hidden `WKWebView` Apple Music web playback engine (`https://music.apple.com`).
///
/// Shares `AppleMusicWebDataStore.shared()` with `AppleMusicWebLoginSession` so signed-in
/// Apple Music subscribers stream full-length FairPlay-protected tracks natively in WebKit
/// on both macOS and iOS/iPadOS without requiring a paid MusicKit App Service entitlement.
@MainActor
final class AppleMusicWebPlayer: NSObject, WKNavigationDelegate {
    static let shared = AppleMusicWebPlayer()

    struct PlaybackStartResult: Equatable, Sendable {
        let duration: TimeInterval
        let isPreview: Bool
        let storefront: String?
        let playedID: String
        var previewDiagnostic: String? = nil
    }

    struct StateUpdate: Equatable, Sendable {
        let state: AppleMusicWebPlaybackState
        let position: TimeInterval
        let duration: TimeInterval
        let isPreview: Bool
        let authorized: Bool
        var previewDiagnostic: String? = nil
    }

    private enum ReadyStatus {
        case authorized(storefront: String?)
        case notAuthorized
    }

    private static let messageHandlerName = "codaAppleMusicPlayer"
    private static let hiddenFrame = CGRect(x: 0, y: 0, width: 1024, height: 768)

    /// Shared `WKUserScript` that keeps `navigator.mediaSession.setActionHandler` from
    /// hijacking Coda's native `MPRemoteCommandCenter` targets. Installed on both the
    /// interactive login `WKWebView` (so adopted WebViews already have it) and fresh WebViews.
    nonisolated static func mediaSessionGuardUserScript() -> WKUserScript {
        WKUserScript(
            source: Self.mediaSessionGuardScript,
            injectionTime: .atDocumentStart,
            forMainFrameOnly: true
        )
    }

    // Callbacks wired by PlayerService / PlayerServiceIOS for the active Apple Music track.
    var onStateChanged: ((StateUpdate) -> Void)?
    var onTrackEnded: (() -> Void)?
    var onError: ((String) -> Void)?

    private var webView: WKWebView?
    private var messageProxy: WeakScriptMessageProxy?
    #if os(macOS)
    private var hostWindow: NonActivatingHiddenWindow?
    private var playbackActivity: NSObjectProtocol?
    #endif

    private var readyTask: Task<ReadyStatus, Error>?
    private var navigationContinuation: CheckedContinuation<Void, Error>?
    private var pollTask: Task<Void, Never>?
    private var pendingControlTask: Task<Void, Never>?

    private var isEngineLoaded = false
    private var loadedStorefront: String?
    private var loadedToken: String?
    private var desiredVolume: Float = 1.0

    private var playbackEpoch: UInt64 = 0
    private var isStartingTrack = false
    private var activeTrackExpectedDuration: TimeInterval = 0
    private var activeTrackID: String?
    private var lastPlaybackState: AppleMusicWebPlaybackState = .none
    private var hasObservedPlaying = false
    private var didReportEnded = false
    private var didReportPreview = false
    private var clock = AppleMusicWebClock()

    private override init() {
        super.init()
    }

    /// Smooth interpolated playback position for frame-synced karaoke lyrics & scrubbers.
    var currentPlaybackTime: TimeInterval {
        clock.currentPosition(now: Self.monotonicNow())
    }

    var currentDuration: TimeInterval {
        clock.duration
    }

    var isActivelyPlaying: Bool {
        lastPlaybackState == .playing
    }

    // MARK: - Public playback API

    /// Adopts the live, already-authorized `WKWebView` directly from `AppleMusicWebLoginSession`
    /// right after interactive Apple ID sign-in succeeds, preserving the full in-memory MusicKit JS
    /// session, cookies, and FairPlay EME state with zero cold-start teardown.
    func adoptAuthenticatedWebView(_ adoptedWebView: WKWebView, token: String, storefront: String) {
        tearDownWebView()

        let normalizedToken = AppleMusicAuth.normalizeUserToken(token)
        let normalizedSF = AppleMusicAuth.normalizeStorefront(storefront) ?? "cn"

        adoptedWebView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
        let proxy = WeakScriptMessageProxy(target: self)
        adoptedWebView.configuration.userContentController.add(proxy, name: Self.messageHandlerName)
        self.messageProxy = proxy

        adoptedWebView.navigationDelegate = self
        adoptedWebView.uiDelegate = nil
        configureHiddenPresentation(for: adoptedWebView)
        self.webView = adoptedWebView
        self.loadedToken = normalizedToken
        self.loadedStorefront = normalizedSF

        let pageSF = AppleMusicWebLoginSession.storefrontFromURL(adoptedWebView.url)
        if pageSF == nil || pageSF == normalizedSF {
            self.isEngineLoaded = true
            Task { @MainActor [weak self] in
                guard let self, self.webView === adoptedWebView else { return }
                await self.installBridgeIfNeeded()
            }
        } else {
            // The user signed in via one storefront URL (e.g. /cn/home) using an Apple ID
            // whose real storefront is different (e.g. us/jp): navigate the adopted WebView
            // to the verified storefront while keeping its live cookies & session intact.
            self.isEngineLoaded = false
            let task = Task<ReadyStatus, Error> { @MainActor [weak self] in
                guard let self, self.webView === adoptedWebView else {
                    throw AppleMusicWebPlayerError.cancelled
                }
                guard let url = Self.playerURL(storefront: normalizedSF) else {
                    throw AppleMusicWebPlayerError.engineUnavailable("无效的 Apple Music 地址")
                }
                try await self.loadPage(url, in: adoptedWebView)
                guard let snap = await self.waitForMusicKitReady(timeoutSeconds: 18), snap.ready else {
                    throw AppleMusicWebPlayerError.engineUnavailable("MusicKit JS 加载超时，请检查网络连接")
                }
                var current = snap
                if !current.authorized {
                    for _ in 0..<12 {
                        try await Task.sleep(for: .milliseconds(250))
                        try Task.checkCancellation()
                        if let refreshed = await self.pollSnapshot(), refreshed.ready {
                            current = refreshed
                            if refreshed.authorized { break }
                        }
                    }
                }
                self.loadedStorefront = normalizedSF
                self.loadedToken = normalizedToken
                self.isEngineLoaded = true
                await self.installBridgeIfNeeded()
                return current.authorized ? .authorized(storefront: current.storefront) : .notAuthorized
            }
            self.readyTask = task
            Task { @MainActor [weak self] in
                _ = try? await task.value
                if let self, self.readyTask == task {
                    self.readyTask = nil
                }
            }
        }
    }

    /// Pre-warms the hidden `music.apple.com` engine when the user is signed in to Apple Music,
    /// reducing first-track startup latency without producing any audio.
    func warmUpIfSignedIn() {
        guard AppleMusicAuth.shared.isLoggedIn else { return }
        if isEngineLoaded, loadedToken == AppleMusicAuth.shared.mediaUserToken { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            _ = try? await self.ensureReady(allowAuthReload: true)
        }
    }

    /// Plays a full-length Apple Music track via MusicKit JS v3 inside the hidden `WKWebView`.
    func play(track: Track, resumeAt: TimeInterval = 0, volume: Float = 1.0) async throws -> PlaybackStartResult {
        guard AppleMusicAuth.shared.isLoggedIn else {
            throw AppleMusicWebPlayerError.notSignedIn
        }

        desiredVolume = min(max(0, volume), 1)
        playbackEpoch &+= 1
        let myEpoch = playbackEpoch
        pendingControlTask?.cancel()
        pendingControlTask = nil
        isStartingTrack = true
        hasObservedPlaying = false
        didReportEnded = false
        didReportPreview = false
        activeTrackExpectedDuration = track.duration
        activeTrackID = nil
        lastPlaybackState = .loading
        clock.reset(position: resumeAt, duration: track.duration)
        stopStatusPolling()

        defer {
            if playbackEpoch == myEpoch {
                isStartingTrack = false
            }
        }

        #if os(iOS)
        if let webView {
            attachToWindowIfNeeded(webView)
        }
        #endif

        let readyStatus = try await ensureReady(allowAuthReload: true)
        try Task.checkCancellation()
        guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }

        switch readyStatus {
        case .authorized:
            break
        case .notAuthorized:
            throw AppleMusicWebPlayerError.notAuthorized
        }

        let accountSF = AppleMusicAuth.shared.storefront
        let ref = track.platformSong?.appleMusic
        var resolvedCatalogID: String?
        if (ref?.catalogID ?? "").isEmpty, let song = track.platformSong {
            resolvedCatalogID = await AppleMusicAPI.shared.resolveCatalogSongID(for: song, storefront: accountSF)
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
        }

        var candidates = Self.candidatePlaybackIDs(for: ref, resolvedCatalogID: resolvedCatalogID)
        var usedStorefrontSearch = false
        if candidates.isEmpty, let fallbackID = await Self.searchStorefrontCatalogID(for: track) {
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
            candidates.append(fallbackID)
            usedStorefrontSearch = true
        }
        guard !candidates.isEmpty else {
            throw AppleMusicWebPlayerError.trackUnavailable("缺少 Apple Music 曲目 ID")
        }

        var lastErrorText = ""
        var succeededID: String?
        var initialSnapshot: AppleMusicWebSnapshot?

        for candidate in candidates {
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
            let result = try await invokePlayScript(targetID: candidate, resumeAt: resumeAt, volume: desiredVolume)
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
            if result.ok {
                succeededID = candidate
                initialSnapshot = result.snapshot
                break
            }
            if result.code == "NOT_AUTHORIZED" {
                throw AppleMusicWebPlayerError.notAuthorized
            }
            if let err = result.error, !err.isEmpty {
                lastErrorText = err
            }
        }

        // Storefront mismatch fallback: if the track's original ID came from another region
        // and failed to queue, search the user's own storefront once by title + artist.
        if succeededID == nil,
           !usedStorefrontSearch,
           let remappedID = await Self.searchStorefrontCatalogID(for: track),
           !candidates.contains(remappedID) {
            usedStorefrontSearch = true
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
            let result = try await invokePlayScript(targetID: remappedID, resumeAt: resumeAt, volume: desiredVolume)
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
            if result.ok {
                succeededID = remappedID
                initialSnapshot = result.snapshot
            } else if result.code == "NOT_AUTHORIZED" {
                throw AppleMusicWebPlayerError.notAuthorized
            } else if let err = result.error, !err.isEmpty {
                lastErrorText = err
            }
        }

        guard var playedID = succeededID else {
            throw AppleMusicWebPlayerError.trackUnavailable(lastErrorText)
        }

        var latest = try await waitForPlaybackSettle(initial: initialSnapshot, epoch: myEpoch)

        // Self-recovery when MusicKit JS returned a 30s preview instead of full playback:
        // 1. If the loaded page storefront mismatches the account's real storefront (or auth dropped),
        //    reload the WebView at the account storefront and retry once.
        if let snap = latest {
            let expectedDur = max(track.duration, snap.metadataDuration)
            let previewDetected = Self.isLikelyPreviewOnly(
                authorized: snap.authorized,
                playbackDuration: snap.playbackDuration,
                expectedDuration: expectedDur,
                isPreviewItem: snap.isPreviewItem
            )
            if previewDetected {
                let pageSF = Self.storefrontFromPath(snap.urlPath)
                    ?? AppleMusicWebLoginSession.storefrontFromURL(webView?.url)
                let targetSF = snap.storefront ?? accountSF
                if (!snap.authorized || (pageSF != nil && pageSF != targetSF)),
                   let wv = webView,
                   let targetURL = Self.playerURL(storefront: targetSF) {
                    isEngineLoaded = false
                    try await loadPage(targetURL, in: wv)
                    if let readySnap = await waitForMusicKitReady(timeoutSeconds: 15), readySnap.ready {
                        var current = readySnap
                        if !current.authorized {
                            for _ in 0..<10 {
                                try await Task.sleep(for: .milliseconds(250))
                                try Task.checkCancellation()
                                guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
                                if let refreshed = await pollSnapshot(), refreshed.ready, refreshed.authorized {
                                    current = refreshed
                                    break
                                }
                            }
                        }
                        loadedStorefront = targetSF
                        isEngineLoaded = true
                        await installBridgeIfNeeded()
                        if current.authorized {
                            let retried = try await invokePlayScript(targetID: playedID, resumeAt: resumeAt, volume: desiredVolume)
                            try Task.checkCancellation()
                            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
                            if retried.ok {
                                latest = try await waitForPlaybackSettle(initial: retried.snapshot, epoch: myEpoch)
                            }
                        }
                    }
                }
            }
        }

        // 2. If still playing a 30s preview and the catalog ID may belong to another region,
        //    search the account's storefront once and retry with the local catalog ID.
        if let snap = latest, !usedStorefrontSearch {
            let expectedDur = max(track.duration, snap.metadataDuration)
            let stillPreview = Self.isLikelyPreviewOnly(
                authorized: snap.authorized,
                playbackDuration: snap.playbackDuration,
                expectedDuration: expectedDur,
                isPreviewItem: snap.isPreviewItem
            )
            if stillPreview,
               let remappedID = await Self.searchStorefrontCatalogID(for: track),
               remappedID != playedID {
                try Task.checkCancellation()
                guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
                let retried = try await invokePlayScript(targetID: remappedID, resumeAt: resumeAt, volume: desiredVolume)
                try Task.checkCancellation()
                guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
                if retried.ok {
                    playedID = remappedID
                    latest = try await waitForPlaybackSettle(initial: retried.snapshot, epoch: myEpoch)
                }
            }
        }

        guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
        activeTrackID = playedID

        let now = Self.monotonicNow()
        let effectiveDuration: TimeInterval
        let isPreview: Bool
        let resolvedStorefront: String?
        let previewDiagnostic: String?

        if let latest {
            let expectedDur = max(track.duration, latest.metadataDuration)
            effectiveDuration = latest.effectiveDuration > 0 ? latest.effectiveDuration : track.duration
            isPreview = Self.isLikelyPreviewOnly(
                authorized: latest.authorized,
                playbackDuration: latest.playbackDuration,
                expectedDuration: expectedDur,
                isPreviewItem: latest.isPreviewItem
            )
            previewDiagnostic = isPreview
                ? Self.previewDiagnosticMessage(snapshot: latest, expectedDuration: expectedDur, accountStorefront: accountSF)
                : nil
            resolvedStorefront = latest.storefront ?? loadedStorefront
            lastPlaybackState = latest.state
            if latest.state == .playing || latest.position > 0.25 {
                hasObservedPlaying = true
            }
            clock.applySnapshot(state: latest.state, position: latest.position, duration: effectiveDuration, now: now)
        } else {
            effectiveDuration = track.duration
            isPreview = false
            previewDiagnostic = nil
            resolvedStorefront = loadedStorefront
            lastPlaybackState = .playing
            clock.setPlaying(true, now: now)
        }

        didReportPreview = isPreview
        beginPlaybackActivityIfNeeded()
        startStatusPolling(for: myEpoch)

        return PlaybackStartResult(
            duration: effectiveDuration,
            isPreview: isPreview,
            storefront: resolvedStorefront,
            playedID: playedID,
            previewDiagnostic: previewDiagnostic
        )
    }

    private func waitForPlaybackSettle(initial: AppleMusicWebSnapshot?, epoch myEpoch: UInt64) async throws -> AppleMusicWebSnapshot? {
        // Give MusicKit JS a brief settle window so `currentPlaybackDuration` and `playbackState`
        // reflect the real HLS/FairPlay stream (typically 200–800ms, capped at 3.0s).
        var latest = initial
        for _ in 0..<20 {
            if let snap = latest, snap.playbackDuration > 0, (snap.state == .playing || snap.position > 0.02) {
                break
            }
            try await Task.sleep(for: .milliseconds(150))
            try Task.checkCancellation()
            guard playbackEpoch == myEpoch else { throw AppleMusicWebPlayerError.cancelled }
            if let polled = await pollSnapshot() {
                latest = polled
            }
        }
        return latest
    }

    func pause() {
        let now = Self.monotonicNow()
        clock.setPlaying(false, now: now)
        lastPlaybackState = .paused
        endPlaybackActivity()
        stopStatusPolling()
        let cmdEpoch = playbackEpoch
        pendingControlTask?.cancel()
        guard webView != nil else { return }
        pendingControlTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.playbackEpoch == cmdEpoch, let webView = self.webView else { return }
            _ = try? await webView.callAsyncJavaScript(Self.pauseScript, arguments: [:], in: nil, contentWorld: .page)
        }
    }

    @discardableResult
    func resume() async -> Bool {
        guard let webView, isEngineLoaded else { return false }
        #if os(iOS)
        attachToWindowIfNeeded(webView)
        #endif
        pendingControlTask?.cancel()
        pendingControlTask = nil
        let myEpoch = playbackEpoch
        guard let raw = try? await webView.callAsyncJavaScript(Self.resumeScript, arguments: [:], in: nil, contentWorld: .page),
              playbackEpoch == myEpoch,
              let status = raw as? String,
              status == "OK" else {
            return false
        }
        let now = Self.monotonicNow()
        lastPlaybackState = .playing
        clock.setPlaying(true, now: now)
        beginPlaybackActivityIfNeeded()
        startStatusPolling(for: myEpoch)
        return true
    }

    func seek(to seconds: TimeInterval) {
        guard seconds.isFinite else { return }
        let target = max(0, seconds)
        let now = Self.monotonicNow()
        clock.noteSeek(to: target, isPlaying: lastPlaybackState == .playing, now: now)
        let cmdEpoch = playbackEpoch
        pendingControlTask?.cancel()
        guard webView != nil, isEngineLoaded else { return }
        pendingControlTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.playbackEpoch == cmdEpoch, let webView = self.webView else { return }
            _ = try? await webView.callAsyncJavaScript(
                Self.seekScript,
                arguments: ["seconds": target],
                in: nil,
                contentWorld: .page
            )
        }
    }

    func setVolume(_ value: Float) {
        let clamped = min(max(0, value), 1)
        desiredVolume = clamped
        guard let webView, isEngineLoaded else { return }
        Task { @MainActor in
            _ = try? await webView.callAsyncJavaScript(
                Self.volumeScript,
                arguments: ["volume": Double(clamped)],
                in: nil,
                contentWorld: .page
            )
        }
    }

    /// Replays the active track from 0:00 (used for single-track repeat).
    @discardableResult
    func replayCurrentTrack() async -> Bool {
        guard let webView, isEngineLoaded else { return false }
        pendingControlTask?.cancel()
        pendingControlTask = nil
        let myEpoch = playbackEpoch
        didReportEnded = false
        hasObservedPlaying = false
        let now = Self.monotonicNow()
        clock.reset(position: 0, duration: clock.duration)
        guard let raw = try? await webView.callAsyncJavaScript(
            Self.replayScript,
            arguments: ["volume": Double(desiredVolume)],
            in: nil,
            contentWorld: .page
        ), playbackEpoch == myEpoch, let status = raw as? String, status == "OK" else {
            return false
        }
        lastPlaybackState = .playing
        clock.setPlaying(true, now: now)
        beginPlaybackActivityIfNeeded()
        startStatusPolling(for: myEpoch)
        return true
    }

    /// Stops audio playback while keeping the warm `WKWebView` alive for instant next-track start.
    func stop() {
        playbackEpoch &+= 1
        let stopEpoch = playbackEpoch
        isStartingTrack = false
        hasObservedPlaying = false
        didReportEnded = false
        didReportPreview = false
        activeTrackID = nil
        lastPlaybackState = .stopped
        clock.reset(position: 0, duration: 0)
        onStateChanged = nil
        onTrackEnded = nil
        onError = nil
        stopStatusPolling()
        endPlaybackActivity()
        pendingControlTask?.cancel()
        guard webView != nil else { return }
        pendingControlTask = Task { @MainActor [weak self] in
            guard let self, !Task.isCancelled, self.playbackEpoch == stopEpoch, let webView = self.webView else { return }
            _ = try? await webView.callAsyncJavaScript(Self.stopScript, arguments: [:], in: nil, contentWorld: .page)
        }
    }

    /// Tears down the hidden WebView before interactive web login without clearing cookies.
    func teardownForInteractiveLogin() {
        tearDownWebView()
    }

    /// Called when `AppleMusicAuth.shared.restore` switches the active Apple Music account or token.
    /// Tears down any stale WebView so the next play reconciles cookies cleanly (preserving the
    /// full web session if the persistent store already holds the newly signed-in token).
    func handleActiveAccountChanged(mediaUserToken: String, storefront: String?) {
        let normalized = AppleMusicAuth.normalizeUserToken(mediaUserToken)
        let normalizedSF = AppleMusicAuth.normalizeStorefront(storefront)
        if webView != nil && (loadedToken != normalized || loadedStorefront != normalizedSF) {
            tearDownWebView()
        }
    }

    /// Called when `AppleMusicAuth.shared.logout()` signs out of Apple Music.
    func handleLogout() {
        tearDownWebView()
        Task { @MainActor in
            await AppleMusicWebDataStore.clearAppleMusicData()
        }
    }

    /// Tears down the hidden WebView and optionally wipes stored Apple Music cookies/data.
    func resetSession(clearCookies: Bool) async {
        tearDownWebView()
        if clearCookies {
            await AppleMusicWebDataStore.clearAppleMusicData()
        }
    }

    // MARK: - Engine bootstrap & WebView lifecycle

    private func ensureReady(allowAuthReload: Bool) async throws -> ReadyStatus {
        let activeToken = AppleMusicAuth.shared.mediaUserToken
        let activeSF = AppleMusicAuth.normalizeStorefront(AppleMusicAuth.shared.storefront) ?? "cn"

        if isEngineLoaded, webView != nil, loadedToken == activeToken, loadedStorefront == activeSF {
            if let snap = await pollSnapshot(), snap.ready {
                if snap.authorized {
                    await installBridgeIfNeeded()
                    return .authorized(storefront: snap.storefront)
                }
                if !allowAuthReload {
                    return .notAuthorized
                }
            }
        }

        if let existing = readyTask {
            return try await existing.value
        }

        let task = Task<ReadyStatus, Error> { @MainActor [weak self] in
            guard let self else { throw AppleMusicWebPlayerError.cancelled }
            return try await self.bootstrapEngine(
                token: activeToken,
                storefront: activeSF,
                allowAuthReload: allowAuthReload
            )
        }
        readyTask = task
        defer { readyTask = nil }
        return try await task.value
    }

    private func bootstrapEngine(token: String, storefront: String, allowAuthReload: Bool) async throws -> ReadyStatus {
        let store = AppleMusicWebDataStore.shared()
        let createdFreshWebView = (webView == nil)
        let wv = ensureWebView(dataStore: store)
        #if os(iOS)
        attachToWindowIfNeeded(wv)
        #endif

        let syncOutcome = await AppleMusicWebDataStore.syncMediaUserToken(
            token,
            in: wv.configuration.websiteDataStore
        )
        try Task.checkCancellation()

        // If cookies changed (account switch or freshly seeded token) or storefront changed,
        // reload the page so MusicKit JS initializes with the current token.
        let needsReload = createdFreshWebView
            || !isEngineLoaded
            || loadedStorefront != storefront
            || loadedToken != token
            || syncOutcome == .replacedAndSeeded
            || syncOutcome == .seeded

        if needsReload {
            isEngineLoaded = false
            guard let url = Self.playerURL(storefront: storefront) else {
                throw AppleMusicWebPlayerError.engineUnavailable("无效的 Apple Music 地址")
            }
            try await loadPage(url, in: wv)
        }

        var snapshot = await waitForMusicKitReady(timeoutSeconds: 18)
        try Task.checkCancellation()

        guard var snap = snapshot, snap.ready else {
            throw AppleMusicWebPlayerError.engineUnavailable("MusicKit JS 加载超时，请检查网络连接")
        }

        // MusicKit JS occasionally finishes hydrating `isAuthorized` shortly after `getInstance()` appears.
        if !snap.authorized {
            for _ in 0..<12 {
                try await Task.sleep(for: .milliseconds(250))
                try Task.checkCancellation()
                if let refreshed = await pollSnapshot(), refreshed.ready {
                    snap = refreshed
                    if refreshed.authorized { break }
                }
            }
        }

        // One clean cookie-reseed + reload retry if the first load didn't pick up the token yet.
        if !snap.authorized, allowAuthReload, !token.isEmpty {
            _ = await AppleMusicWebDataStore.syncMediaUserToken(token, in: store)
            if let url = Self.playerURL(storefront: storefront) {
                try await loadPage(url, in: wv)
                snapshot = await waitForMusicKitReady(timeoutSeconds: 15)
                try Task.checkCancellation()
                if let reloaded = snapshot, reloaded.ready {
                    snap = reloaded
                    if !snap.authorized {
                        for _ in 0..<10 {
                            try await Task.sleep(for: .milliseconds(250))
                            try Task.checkCancellation()
                            if let refreshed = await pollSnapshot(), refreshed.ready, refreshed.authorized {
                                snap = refreshed
                                break
                            }
                        }
                    }
                }
            }
        }

        loadedStorefront = storefront
        loadedToken = token
        isEngineLoaded = true
        await installBridgeIfNeeded()

        return snap.authorized ? .authorized(storefront: snap.storefront) : .notAuthorized
    }

    private func ensureWebView(dataStore: WKWebsiteDataStore) -> WKWebView {
        if let existing = webView {
            return existing
        }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = dataStore
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        #endif

        // Keep `navigator.mediaSession.setActionHandler` from overriding Coda's native
        // `MPRemoteCommandCenter` targets without altering MusicKit JS audio playback.
        configuration.userContentController.addUserScript(Self.mediaSessionGuardUserScript())

        let proxy = WeakScriptMessageProxy(target: self)
        configuration.userContentController.add(proxy, name: Self.messageHandlerName)
        self.messageProxy = proxy

        let wv = WKWebView(frame: Self.hiddenFrame, configuration: configuration)
        wv.navigationDelegate = self
        #if DEBUG
        if #available(macOS 13.3, iOS 16.4, *) {
            wv.isInspectable = true
        }
        #endif

        configureHiddenPresentation(for: wv)
        self.webView = wv
        return wv
    }

    private func configureHiddenPresentation(for wv: WKWebView) {
        #if os(macOS)
        wv.frame = Self.hiddenFrame
        let window = NonActivatingHiddenWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: Self.hiddenFrame.width, height: Self.hiddenFrame.height),
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )
        window.alphaValue = 0.01
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary, .canJoinAllSpaces]
        window.contentView = wv
        window.orderBack(nil)
        self.hostWindow = window
        #elseif os(iOS)
        wv.alpha = 0.01
        wv.isOpaque = false
        wv.backgroundColor = .clear
        wv.isUserInteractionEnabled = false
        wv.isAccessibilityElement = false
        wv.accessibilityElementsHidden = true
        wv.scrollView.isScrollEnabled = false
        wv.frame = Self.hiddenFrame
        attachToWindowIfNeeded(wv)
        #endif
    }

    #if os(iOS)
    private func attachToWindowIfNeeded(_ webView: WKWebView) {
        if webView.window != nil { return }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
            ?? scenes.first
        let hostWindow = activeScene?.windows.first(where: \.isKeyWindow)
            ?? activeScene?.windows.first
        guard let hostWindow else { return }
        webView.frame = Self.hiddenFrame
        hostWindow.insertSubview(webView, at: 0)
    }
    #endif

    private func tearDownWebView() {
        playbackEpoch &+= 1
        isStartingTrack = false
        hasObservedPlaying = false
        didReportEnded = false
        didReportPreview = false
        activeTrackID = nil
        lastPlaybackState = .none
        isEngineLoaded = false
        loadedStorefront = nil
        loadedToken = nil
        clock.reset(position: 0, duration: 0)
        onStateChanged = nil
        onTrackEnded = nil
        onError = nil

        readyTask?.cancel()
        readyTask = nil
        pendingControlTask?.cancel()
        pendingControlTask = nil
        stopStatusPolling()
        endPlaybackActivity()

        if let cont = navigationContinuation {
            navigationContinuation = nil
            cont.resume(throwing: AppleMusicWebPlayerError.cancelled)
        }

        if let wv = webView {
            wv.stopLoading()
            wv.navigationDelegate = nil
            wv.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageHandlerName)
            #if os(iOS)
            wv.removeFromSuperview()
            #endif
        }
        webView = nil
        messageProxy = nil

        #if os(macOS)
        hostWindow?.contentView = nil
        hostWindow?.orderOut(nil)
        hostWindow = nil
        #endif
    }

    private func loadPage(_ url: URL, in webView: WKWebView) async throws {
        if let pending = navigationContinuation {
            navigationContinuation = nil
            pending.resume(throwing: AppleMusicWebPlayerError.cancelled)
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.navigationContinuation = continuation
                webView.load(URLRequest(url: url))
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let pending = self.navigationContinuation else { return }
                self.navigationContinuation = nil
                pending.resume(throwing: AppleMusicWebPlayerError.cancelled)
            }
        }
    }

    private func waitForMusicKitReady(timeoutSeconds: TimeInterval) async -> AppleMusicWebSnapshot? {
        let deadline = ContinuousClock.now + .milliseconds(Int(timeoutSeconds * 1000))
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return nil }
            if let snap = await pollSnapshot(), snap.ready {
                return snap
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return nil
    }

    // MARK: - JS execution & status polling

    private func installBridgeIfNeeded() async {
        guard let webView else { return }
        _ = try? await webView.callAsyncJavaScript(
            Self.installBridgeScript,
            arguments: ["handlerName": Self.messageHandlerName],
            in: nil,
            contentWorld: .page
        )
    }

    private func invokePlayScript(targetID: String, resumeAt: TimeInterval, volume: Float) async throws -> AppleMusicWebPlayCommandResult {
        guard let webView else {
            throw AppleMusicWebPlayerError.engineUnavailable("播放器实例未就绪")
        }
        let raw = try await webView.callAsyncJavaScript(
            Self.playScript,
            arguments: [
                "targetId": targetID,
                "volume": Double(volume),
                "resumeAt": max(0, resumeAt.isFinite ? resumeAt : 0),
            ],
            in: nil,
            contentWorld: .page
        )
        guard let jsonText = raw as? String,
              let parsed = Self.parsePlayCommandJSON(jsonText) else {
            return AppleMusicWebPlayCommandResult(ok: false, code: "INVALID_RESPONSE", error: "播放器返回了无法识别的状态", snapshot: nil)
        }
        return parsed
    }

    private func pollSnapshot() async -> AppleMusicWebSnapshot? {
        guard let webView else { return nil }
        guard let raw = try? await webView.callAsyncJavaScript(Self.snapshotScript, arguments: [:], in: nil, contentWorld: .page),
              let jsonText = raw as? String else {
            return nil
        }
        return Self.parseSnapshotJSON(jsonText)
    }

    private func startStatusPolling(for epoch: UInt64) {
        stopStatusPolling()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard !Task.isCancelled, let self, self.playbackEpoch == epoch else { return }
                if let snap = await self.pollSnapshot(), snap.ready {
                    guard self.playbackEpoch == epoch else { return }
                    self.handleBridgeSnapshot(snap)
                }
            }
        }
    }

    private func stopStatusPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    fileprivate func handleScriptMessage(_ message: WKScriptMessage) {
        guard let jsonText = message.body as? String,
              let snapshot = Self.parseSnapshotJSON(jsonText),
              snapshot.ready else { return }
        handleBridgeSnapshot(snapshot)
    }

    private func handleBridgeSnapshot(_ snapshot: AppleMusicWebSnapshot) {
        guard !isStartingTrack, activeTrackID != nil else { return }

        let now = Self.monotonicNow()
        let effectiveDuration = snapshot.effectiveDuration > 0 ? snapshot.effectiveDuration : clock.duration
        clock.applySnapshot(
            state: snapshot.state,
            position: snapshot.position,
            duration: effectiveDuration,
            now: now
        )
        lastPlaybackState = snapshot.state

        if snapshot.state == .playing || snapshot.position > 0.25 {
            hasObservedPlaying = true
        }

        if let err = snapshot.error, !err.isEmpty {
            onError?(err)
        }

        let expectedDur = max(activeTrackExpectedDuration, snapshot.metadataDuration)
        let isPreview = didReportPreview || Self.isLikelyPreviewOnly(
            authorized: snapshot.authorized,
            playbackDuration: snapshot.playbackDuration,
            expectedDuration: expectedDur,
            isPreviewItem: snapshot.isPreviewItem
        )
        let diagnostic = isPreview && !didReportPreview
            ? Self.previewDiagnosticMessage(snapshot: snapshot, expectedDuration: expectedDur, accountStorefront: AppleMusicAuth.shared.storefront)
            : nil
        didReportPreview = isPreview

        let pos = clock.currentPosition(now: now)
        onStateChanged?(StateUpdate(
            state: snapshot.state,
            position: pos,
            duration: effectiveDuration,
            isPreview: isPreview,
            authorized: snapshot.authorized,
            previewDiagnostic: diagnostic
        ))

        if !didReportEnded, Self.didReachTrackEnd(
            state: snapshot.state,
            hasObservedPlaying: hasObservedPlaying,
            position: max(pos, snapshot.position),
            duration: effectiveDuration
        ) {
            didReportEnded = true
            endPlaybackActivity()
            stopStatusPolling()
            onTrackEnded?()
        }
    }

    private func beginPlaybackActivityIfNeeded() {
        #if os(macOS)
        guard playbackActivity == nil else { return }
        playbackActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "Apple Music Web Playback"
        )
        #endif
    }

    private func endPlaybackActivity() {
        #if os(macOS)
        if let activity = playbackActivity {
            ProcessInfo.processInfo.endActivity(activity)
            playbackActivity = nil
        }
        #endif
    }

    private static func searchStorefrontCatalogID(for track: Track) async -> String? {
        let keyword = [track.name, track.artistNames]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !keyword.isEmpty,
              let page = try? await AppleMusicAPI.shared.search(keyword: keyword, type: .songs, limit: 5, offset: 0) else {
            return nil
        }
        let titleKey = track.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = page.songs.first(where: { $0.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == titleKey }),
           let cid = exact.appleMusic?.catalogID, !cid.isEmpty {
            return cid
        }
        return page.songs.first?.appleMusic?.catalogID
    }

    private static func monotonicNow() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView else { return }
        if let cont = navigationContinuation {
            navigationContinuation = nil
            cont.resume()
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView, error: error)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationFailure(webView, error: error)
    }

    private func handleNavigationFailure(_ webView: WKWebView, error: Error) {
        guard webView === self.webView else { return }
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        if let cont = navigationContinuation {
            navigationContinuation = nil
            cont.resume(throwing: AppleMusicWebPlayerError.engineUnavailable(error.localizedDescription))
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(AppleMusicWebLoginSession.isAllowedNavigationURL(url) ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView else { return }
        let hadActiveTrack = activeTrackID != nil && !didReportEnded
        let errorHandler = onError
        tearDownWebView()
        if hadActiveTrack {
            errorHandler?("Apple Music 网页播放进程意外中断，请重新播放")
        }
    }

    // MARK: - Pure helpers (unit-tested)

    nonisolated static func playerURL(storefront: String) -> URL? {
        let sf = AppleMusicAuth.normalizeStorefront(storefront) ?? "cn"
        return URL(string: "\(AppleMusicAuth.webOrigin)/\(sf)/search")
    }

    nonisolated static func storefrontFromPath(_ path: String?) -> String? {
        guard let path else { return nil }
        let first = path.split(separator: "/").first.map(String.init)
        return AppleMusicAuth.normalizeStorefront(first)
    }

    nonisolated static func candidatePlaybackIDs(for ref: AppleMusicTrackReference?,
                                                 resolvedCatalogID: String? = nil) -> [String] {
        let raw: [String?] = [
            resolvedCatalogID,
            ref?.catalogID,
            ref?.libraryID,
            ref?.songID,
        ]
        var result: [String] = []
        var seen = Set<String>()
        for value in raw {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !trimmed.isEmpty,
                  seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }

    nonisolated static func isLikelyPreviewOnly(authorized: Bool,
                                                playbackDuration: TimeInterval,
                                                expectedDuration: TimeInterval,
                                                isPreviewItem: Bool = false) -> Bool {
        if !authorized { return true }
        if isPreviewItem { return true }
        guard playbackDuration.isFinite, playbackDuration > 0 else { return false }
        if expectedDuration.isFinite, expectedDuration >= 45, playbackDuration <= 32.5 {
            return true
        }
        return false
    }

    nonisolated static func previewDiagnosticMessage(snapshot: AppleMusicWebSnapshot,
                                                     expectedDuration: TimeInterval,
                                                     accountStorefront: String?) -> String {
        let sf = (snapshot.storefront ?? AppleMusicAuth.normalizeStorefront(accountStorefront) ?? "unknown").uppercased()
        let pageSF = storefrontFromPath(snapshot.urlPath)?.uppercased()
        let drmText = snapshot.drmSupported.map { $0 ? "on" : "off" } ?? "unknown"
        let playSecs = snapshot.playbackDuration.isFinite ? Int(snapshot.playbackDuration.rounded()) : 0
        let expSecs = expectedDuration.isFinite ? Int(expectedDuration.rounded()) : 0

        if !snapshot.authorized {
            return "Apple Music 网页会话未授权，请在设置中重新登录 Apple Music（auth=false, token=\(snapshot.hasToken), sf=\(sf)）"
        }
        if snapshot.drmSupported == false {
            return "当前 WebView 未启用 FairPlay DRM，仅可试听 30 秒（drm=off, sf=\(sf)）"
        }
        if let pageSF, pageSF != sf {
            return "Apple Music 地区不匹配（账号 \(sf) / 页面 \(pageSF)），当前仅可试听 30 秒"
        }
        return "Apple Music 当前仅可试听 30 秒（请确认订阅有效或该曲目在 \(sf) 区有版权；auth=true, drm=\(drmText), dur=\(playSecs)s/\(expSecs)s）"
    }

    nonisolated static func didReachTrackEnd(state: AppleMusicWebPlaybackState,
                                             hasObservedPlaying: Bool,
                                             position: TimeInterval,
                                             duration: TimeInterval) -> Bool {
        guard hasObservedPlaying else { return false }
        if state.isTerminal { return true }
        if (state == .stopped || state == .paused),
           duration.isFinite, duration > 10,
           position.isFinite, position >= duration - 1.2 {
            return true
        }
        return false
    }

    nonisolated static func parseSnapshotJSON(_ text: String) -> AppleMusicWebSnapshot? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return parseSnapshotDictionary(json)
    }

    nonisolated static func parsePlayCommandJSON(_ text: String) -> AppleMusicWebPlayCommandResult? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let ok = (json["ok"] as? Bool) ?? false
        let code = (json["code"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let error = (json["error"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let snapshot = ok ? parseSnapshotDictionary(json, defaultReady: true) : nil
        return AppleMusicWebPlayCommandResult(ok: ok, code: code, error: error, snapshot: snapshot)
    }

    nonisolated private static func parseSnapshotDictionary(_ json: [String: Any], defaultReady: Bool = false) -> AppleMusicWebSnapshot {
        let ready = (json["ready"] as? Bool) ?? defaultReady
        let authorized = (json["authorized"] as? Bool) ?? false
        let storefront = AppleMusicAuth.normalizeStorefront(json["storefront"] as? String)
        let stateCode = (json["state"] as? NSNumber)?.intValue
        let stateName = json["stateName"] as? String
        let state = AppleMusicWebPlaybackState.resolve(stateName: stateName, rawCode: stateCode)
        let pos = max(0, (json["pos"] as? NSNumber)?.doubleValue ?? 0)
        let playbackDur = max(0, (json["playbackDur"] as? NSNumber)?.doubleValue ?? (json["dur"] as? NSNumber)?.doubleValue ?? 0)
        let metaDur = max(0, (json["metaDur"] as? NSNumber)?.doubleValue ?? 0)
        let vol = min(max(0, (json["vol"] as? NSNumber)?.doubleValue ?? 1.0), 1.0)
        let itemID = (json["itemId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let error = (json["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlPath = (json["urlPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasToken = (json["hasToken"] as? Bool) ?? false
        let isPreviewItem = (json["isPreviewItem"] as? Bool) ?? false
        let drmSupported = json["drmSupported"] as? Bool

        return AppleMusicWebSnapshot(
            ready: ready,
            authorized: authorized,
            storefront: storefront,
            state: state,
            position: pos.isFinite ? pos : 0,
            playbackDuration: playbackDur.isFinite ? playbackDur : 0,
            metadataDuration: metaDur.isFinite ? metaDur : 0,
            volume: vol.isFinite ? vol : 1.0,
            itemID: itemID.flatMap { $0.isEmpty ? nil : $0 },
            error: error.flatMap { $0.isEmpty ? nil : $0 },
            urlPath: urlPath.flatMap { $0.isEmpty ? nil : $0 },
            hasToken: hasToken,
            isPreviewItem: isPreviewItem,
            drmSupported: drmSupported
        )
    }

    // MARK: - JavaScript snippets

    private static let mediaSessionGuardScript = #"""
    (() => {
        try {
            if (navigator && navigator.mediaSession && typeof navigator.mediaSession.setActionHandler === 'function') {
                navigator.mediaSession.setActionHandler = function() {};
            }
        } catch (_) {}
    })();
    """#

    private static let snapshotScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return JSON.stringify({ ready: false });
        const item = mk.nowPlayingItem || null;
        const attrs = item && item.attributes ? item.attributes : {};
        const playDur = Number(mk.currentPlaybackDuration || 0);
        const metaDur = Number(attrs.durationInMillis || 0) / 1000;
        const stateNum = Number(mk.playbackState || 0);
        const PS = (window.MusicKit && window.MusicKit.PlaybackStates) || {};
        const hasToken = !!(mk.musicUserToken && String(mk.musicUserToken).trim().length >= 40);
        const isPreviewItem = !!(item && (item.isPreview === true || attrs.isPreview === true || (attrs.playParams && attrs.playParams.isPreview === true)));
        const drmSupported = (typeof window.WebKitMediaKeys === 'function') || !!(navigator && typeof navigator.requestMediaKeySystemAccess === 'function');
        return JSON.stringify({
            ready: true,
            authorized: !!mk.isAuthorized,
            storefront: String(mk.storefrontId || ''),
            state: stateNum,
            stateName: typeof PS[stateNum] === 'string' ? PS[stateNum] : '',
            pos: Number(mk.currentPlaybackTime || 0),
            playbackDur: isFinite(playDur) ? playDur : 0,
            metaDur: isFinite(metaDur) ? metaDur : 0,
            vol: typeof mk.volume === 'number' ? mk.volume : 1.0,
            itemId: item ? String(item.id || (attrs.playParams && attrs.playParams.catalogId) || '') : '',
            urlPath: window.location ? String(window.location.pathname || '') : '',
            hasToken: hasToken,
            isPreviewItem: isPreviewItem,
            drmSupported: drmSupported
        });
    } catch (e) {
        return JSON.stringify({ ready: false, error: String(e && e.message ? e.message : e) });
    }
    """#

    private static let installBridgeScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return false;
        if (window.__codaAMBridgeInstalled) return true;
        window.__codaAMBridgeInstalled = true;
        const post = (extraError) => {
            try {
                const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers[handlerName];
                if (!handler) return;
                const item = mk.nowPlayingItem || null;
                const attrs = item && item.attributes ? item.attributes : {};
                const playDur = Number(mk.currentPlaybackDuration || 0);
                const metaDur = Number(attrs.durationInMillis || 0) / 1000;
                const stateNum = Number(mk.playbackState || 0);
                const PS = (window.MusicKit && window.MusicKit.PlaybackStates) || {};
                const hasToken = !!(mk.musicUserToken && String(mk.musicUserToken).trim().length >= 40);
                const isPreviewItem = !!(item && (item.isPreview === true || attrs.isPreview === true || (attrs.playParams && attrs.playParams.isPreview === true)));
                const drmSupported = (typeof window.WebKitMediaKeys === 'function') || !!(navigator && typeof navigator.requestMediaKeySystemAccess === 'function');
                handler.postMessage(JSON.stringify({
                    ready: true,
                    authorized: !!mk.isAuthorized,
                    storefront: String(mk.storefrontId || ''),
                    state: stateNum,
                    stateName: typeof PS[stateNum] === 'string' ? PS[stateNum] : '',
                    pos: Number(mk.currentPlaybackTime || 0),
                    playbackDur: isFinite(playDur) ? playDur : 0,
                    metaDur: isFinite(metaDur) ? metaDur : 0,
                    vol: typeof mk.volume === 'number' ? mk.volume : 1.0,
                    itemId: item ? String(item.id || (attrs.playParams && attrs.playParams.catalogId) || '') : '',
                    urlPath: window.location ? String(window.location.pathname || '') : '',
                    hasToken: hasToken,
                    isPreviewItem: isPreviewItem,
                    drmSupported: drmSupported,
                    error: extraError || ''
                }));
            } catch (_) {}
        };
        const events = [
            'playbackStateDidChange',
            'playbackTimeDidChange',
            'playbackDurationDidChange',
            'mediaItemDidChange',
            'authorizationStatusDidChange'
        ];
        for (const ev of events) {
            try { mk.addEventListener(ev, () => post('')); } catch (_) {}
        }
        try {
            mk.addEventListener('mediaPlaybackError', (err) => {
                const msg = err && (err.message || err.description || err.errorCode)
                    ? String(err.message || err.description || err.errorCode)
                    : 'Apple Music playback error';
                post(msg);
            });
        } catch (_) {}
        return true;
    } catch (_) {
        return false;
    }
    """#

    private static let playScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return JSON.stringify({ ok: false, code: 'NO_MK', error: 'MusicKit not ready' });
        if (!mk.isAuthorized) return JSON.stringify({ ok: false, code: 'NOT_AUTHORIZED', error: 'MusicKit not authorized' });
        try {
            if (window.MusicKit.PlaybackBitrate && window.MusicKit.PlaybackBitrate.HIGH != null) {
                mk.bitrate = window.MusicKit.PlaybackBitrate.HIGH;
            }
        } catch (_) {}
        try { mk.volume = Number(volume); } catch (_) {}
        try { mk.repeatMode = 0; } catch (_) {}
        try { mk.shuffleMode = 0; } catch (_) {}

        const id = String(targetId || '').trim();
        if (!id) return JSON.stringify({ ok: false, code: 'INVALID_ID', error: 'Empty song ID' });

        const isLibrary = id.startsWith('i.');
        const attempts = isLibrary
            ? [{ song: id, startPlaying: true }, { songs: [id], startWith: 0, startPlaying: true }]
            : [{ songs: [id], startWith: 0, startPlaying: true }, { song: id, startPlaying: true }];

        let queued = false;
        let lastErr = '';
        for (const opts of attempts) {
            try {
                await mk.setQueue(opts);
                queued = true;
                break;
            } catch (e) {
                lastErr = String(e && e.message ? e.message : e);
            }
        }
        if (!queued) {
            return JSON.stringify({ ok: false, code: 'SET_QUEUE_FAILED', error: lastErr || 'setQueue failed' });
        }

        const PS = (window.MusicKit && window.MusicKit.PlaybackStates) || {};
        const playingState = typeof PS.playing === 'number' ? PS.playing : 2;
        if (mk.playbackState !== playingState) {
            try {
                await mk.play();
            } catch (e) {
                return JSON.stringify({ ok: false, code: 'PLAY_FAILED', error: String(e && e.message ? e.message : e) });
            }
        }

        if (Number(resumeAt) > 0.5) {
            try { await mk.seekToTime(Number(resumeAt)); } catch (_) {}
        }

        const item = mk.nowPlayingItem || null;
        const attrs = item && item.attributes ? item.attributes : {};
        const playDur = Number(mk.currentPlaybackDuration || 0);
        const metaDur = Number(attrs.durationInMillis || 0) / 1000;
        const stateNum = Number(mk.playbackState || 0);
        const hasToken = !!(mk.musicUserToken && String(mk.musicUserToken).trim().length >= 40);
        const isPreviewItem = !!(item && (item.isPreview === true || attrs.isPreview === true || (attrs.playParams && attrs.playParams.isPreview === true)));
        const drmSupported = (typeof window.WebKitMediaKeys === 'function') || !!(navigator && typeof navigator.requestMediaKeySystemAccess === 'function');
        return JSON.stringify({
            ok: true,
            ready: true,
            authorized: !!mk.isAuthorized,
            storefront: String(mk.storefrontId || ''),
            state: stateNum,
            stateName: typeof PS[stateNum] === 'string' ? PS[stateNum] : '',
            pos: Number(mk.currentPlaybackTime || 0),
            playbackDur: isFinite(playDur) ? playDur : 0,
            metaDur: isFinite(metaDur) ? metaDur : 0,
            vol: typeof mk.volume === 'number' ? mk.volume : 1.0,
            itemId: item ? String(item.id || (attrs.playParams && attrs.playParams.catalogId) || '') : '',
            urlPath: window.location ? String(window.location.pathname || '') : '',
            hasToken: hasToken,
            isPreviewItem: isPreviewItem,
            drmSupported: drmSupported
        });
    } catch (e) {
        return JSON.stringify({ ok: false, code: 'EXCEPTION', error: String(e && e.message ? e.message : e) });
    }
    """#

    private static let pauseScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return 'NO_MK';
        await mk.pause();
        return 'OK';
    } catch (_) {
        return 'ERR';
    }
    """#

    private static let resumeScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk || !mk.queue || mk.queue.isEmpty) return 'EMPTY';
        await mk.play();
        return 'OK';
    } catch (_) {
        return 'ERR';
    }
    """#

    private static let seekScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk || !mk.queue || mk.queue.isEmpty) return 'EMPTY';
        const PS = (window.MusicKit && window.MusicKit.PlaybackStates) || {};
        const playingState = typeof PS.playing === 'number' ? PS.playing : 2;
        const loadingState = typeof PS.loading === 'number' ? PS.loading : 1;
        const waitingState = typeof PS.waiting === 'number' ? PS.waiting : 8;
        const wasPlaying = mk.playbackState === playingState || mk.playbackState === loadingState || mk.playbackState === waitingState;
        await mk.seekToTime(Math.max(0, Number(seconds) || 0));
        if (wasPlaying && mk.playbackState !== playingState) {
            try { await mk.play(); } catch (_) {}
        }
        return 'OK';
    } catch (_) {
        return 'ERR';
    }
    """#

    private static let volumeScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return 'NO_MK';
        mk.volume = Math.min(1, Math.max(0, Number(volume)));
        return 'OK';
    } catch (_) {
        return 'ERR';
    }
    """#

    private static let replayScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk || !mk.queue || mk.queue.isEmpty) return 'EMPTY';
        try { mk.volume = Math.min(1, Math.max(0, Number(volume))); } catch (_) {}
        await mk.seekToTime(0);
        await mk.play();
        return 'OK';
    } catch (_) {
        return 'ERR';
    }
    """#

    private static let stopScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return 'NO_MK';
        if (typeof mk.stop === 'function') {
            await mk.stop();
        } else {
            await mk.pause();
        }
        return 'OK';
    } catch (_) {
        return 'ERR';
    }
    """#
}

/// Weak proxy breaking the `WKUserContentController` → handler strong reference cycle.
@MainActor
private final class WeakScriptMessageProxy: NSObject, WKScriptMessageHandler {
    weak var target: AppleMusicWebPlayer?

    init(target: AppleMusicWebPlayer) {
        self.target = target
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.handleScriptMessage(message)
    }
}

#if os(macOS)
private final class NonActivatingHiddenWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
#endif
