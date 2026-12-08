// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
#if os(iOS) || CODA_STREAMING_TESTS
@preconcurrency import AVFoundation

enum AudioPlaybackState: Equatable { case idle, loading, paused, playing }

/// AVPlayer-backed deck (0.1.22 lag fix).
///
/// The previous implementation decoded through the custom AudioPlayer
/// (AudioFileStream + AVAudioEngine render chain), which stuttered on
/// track switches and mid-song even for downloaded local files, while
/// AVPlayer-based players on the same device/network were smooth.
/// This deck keeps the exact interface PlayerServiceIOS used, but lets
/// the system player do buffering/decoding/rendering.
///
/// Trade-offs vs the custom engine: no spectrum tap (`sampleSink` is
/// accepted and ignored — it was already disabled), and no HTTP byte
/// tap (`httpDataSink` ignored, so streaming cache fill from playback
/// no longer happens; explicit downloads are unaffected).
@MainActor
final class AudioPlaybackDeck: NSObject {
    var onStateChanged: (() -> Void)?
    var onSeekCompleted: (() -> Void)?
    var onEnded: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    private(set) var state: AudioPlaybackState = .idle
    private(set) var itemIdentifier: Int?
    private(set) var itemID: UUID?
    private(set) var error: Error?
    private(set) var channelCount: AVAudioChannelCount = 2
    private var player: AVPlayer?
    private var playerItem: AVPlayerItem?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var source: URL?
    private var finishedPosition: TimeInterval?
    private var initialSeek: TimeInterval?
    private var isSeeking = false
    /// Bumped on every seek/load/clear so a stale seek completion (rapid
    /// scrubbing, or AVPlayer cancelling the previous seek with
    /// finished=false) cannot flip state or leave `isSeeking` stuck on,
    /// which froze the progress clock after dragging lossless streams.
    private var seekGeneration = 0
    private var wantsPlayback = false
    private var playbackRate: Float = 1
    private var steadyBufferDuration: TimeInterval = 30
    private var outputVolume: Float = 1
    private var observers: [NSKeyValueObservation] = []
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    /// Accepted for interface compatibility; AVPlayer exposes neither tap.
    var httpDataSink: ((HTTPAudioDataChunk) -> Void)?
    var sampleSink: ((AVAudioPCMBuffer) -> Void)?

    var hasCurrentItem: Bool { itemID != nil }
    var sourceURL: URL? { source }
    var isReady: Bool { state == .playing || state == .paused }
    var currentPlaybackTime: TimeInterval? {
        guard let player, !isSeeking, initialSeek == nil else { return nil }
        if let finishedPosition { return finishedPosition }
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? max(seconds, 0) : nil
    }
    func playbackDuration(referenceDuration: TimeInterval) -> TimeInterval? {
        let seconds = playerItem?.duration.seconds
        return Self.validatedDuration(seconds?.isFinite == true ? seconds : nil,
                                      referenceDuration: referenceDuration)
    }

    /// Some external streams contain bogus packet/frame counts. Even a parser's
    /// "exact" duration must agree with the catalog before replacing its clock.
    /// Shorter media remains valid (for example a 30-second preview).
    static func validatedDuration(_ duration: TimeInterval?, referenceDuration: TimeInterval) -> TimeInterval? {
        guard let duration, duration.isFinite, duration > 0 else { return nil }
        if referenceDuration.isFinite, referenceDuration > 0,
           duration > referenceDuration + max(30, referenceDuration * 0.2) {
            return nil
        }
        return duration
    }
    var rate: Float {
        get { state == .playing ? playbackRate : 0 }
        set {
            if newValue == 0 { pause() }
            else {
                playbackRate = newValue
                play()
            }
        }
    }
    var volume: Float {
        get { outputVolume }
        set {
            outputVolume = newValue
            player?.volume = newValue
        }
    }

    func load(_ source: URL, identifier: Int? = nil,
              startAt: TimeInterval = 0, autoplay: Bool = false, bufferDuration: TimeInterval = 8) async -> Bool {
        clear()
        let id = UUID()
        itemID = id
        itemIdentifier = identifier
        self.source = source
        wantsPlayback = autoplay
        initialSeek = max(startAt, 0)
        isSeeking = true
        transition(to: .loading)

        let item = AVPlayerItem(url: source)
        // Start on a small buffer so the first sound comes quickly, then
        // grow to the full forward buffer once ready (finishInitialSeek).
        // A 30/45s target up front made AVPlayer wait before starting.
        steadyBufferDuration = max(bufferDuration, 8)
        item.preferredForwardBufferDuration = source.isFileURL ? steadyBufferDuration : 5
        item.canUseNetworkResourcesForLiveStreamingWhilePaused = true
        attachEffectTap(to: item)
        let player = AVPlayer(playerItem: item)
        player.automaticallyWaitsToMinimizeStalling = false
        player.volume = outputVolume
        self.player = player
        self.playerItem = item
        observe(item: item, player: player, id: id)

        return await withCheckedContinuation { continuation in
            loadContinuation = continuation
            if wantsPlayback { player.playImmediately(atRate: playbackRate) }
        }
    }

    /// 音效 DSP tap. Attached unconditionally: bypass is a no-op in the
    /// tap, and attaching later would need an item rebuild. The audio
    /// track loads async; the mix lands before/just after first sound.
    private func attachEffectTap(to item: AVPlayerItem) {
        Task { @MainActor in
            guard let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
                  self.playerItem === item else { return }
            item.audioMix = AudioEffectProcessor.shared.audioMix(for: track)
        }
    }

    func play() {
        wantsPlayback = true
        guard let player else { return }
        if finishedPosition != nil {
            seek(to: 0)
            return
        }
        player.playImmediately(atRate: playbackRate)
        if isReady { transition(to: .playing) }
    }

    func play(atRate rate: Float) { self.rate = rate }

    func pause() {
        wantsPlayback = false
        player?.pause()
        if hasCurrentItem, !isSeeking { transition(to: .paused) }
    }

    func seek(to seconds: TimeInterval) {
        guard let player, playerItem != nil else { initialSeek = max(seconds, 0); return }
        isSeeking = true
        finishedPosition = nil
        transition(to: .loading)
        seekGeneration += 1
        let generation = seekGeneration
        // Clamp inside the media: seeking at/past the end of a FLAC stream
        // can land past the last frame and never report completion.
        var clamped = max(seconds, 0)
        if let duration = playerItem?.duration.seconds, duration.isFinite, duration > 0 {
            clamped = min(clamped, max(duration - 0.05, 0))
        }
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor in
                guard let self, generation == self.seekGeneration else { return }
                // finished=false with no newer seek means AVPlayer gave up;
                // still clear the seeking flag or the clock stays frozen.
                self.isSeeking = false
                if self.wantsPlayback {
                    self.player?.playImmediately(atRate: self.playbackRate)
                    self.transition(to: .playing)
                } else {
                    self.transition(to: .paused)
                }
                if finished { self.onSeekCompleted?() }
            }
        }
    }

    func clear() {
        seekGeneration += 1
        itemID = nil
        itemIdentifier = nil
        source = nil
        finishedPosition = nil
        observers.forEach { $0.invalidate() }
        observers = []
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        endObserver = nil
        failObserver = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        playerItem = nil
        initialSeek = nil
        isSeeking = false
        wantsPlayback = false
        playbackRate = 1
        error = nil
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        transition(to: .idle)
    }

    private func transition(to newState: AudioPlaybackState) {
        guard state != newState else { return }
        state = newState
        onStateChanged?()
    }

    private func observe(item: AVPlayerItem, player: AVPlayer, id: UUID) {
        observers.append(item.observe(\.status, options: [.new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.itemID == id else { return }
                switch item.status {
                case .readyToPlay:
                    self.finishInitialSeek(id: id)
                case .failed:
                    self.fail(item.error ?? NSError(domain: "Coda.AVPlayerDeck", code: -1), id: id)
                default:
                    break
                }
            }
        })
        observers.append(player.observe(\.timeControlStatus, options: [.new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self, self.itemID == id, self.initialSeek == nil, !self.isSeeking else { return }
                switch player.timeControlStatus {
                case .playing:
                    self.transition(to: .playing)
                case .waitingToPlayAtSpecifiedRate:
                    if self.wantsPlayback { self.transition(to: .loading) }
                case .paused:
                    if !self.wantsPlayback { self.transition(to: .paused) }
                @unknown default:
                    break
                }
            }
        })
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.itemID == id else { return }
                self.finishedPosition = self.playerItem?.duration.seconds.isFinite == true
                    ? self.playerItem?.duration.seconds : self.currentPlaybackTime
                self.isSeeking = false
                self.wantsPlayback = false
                self.loadContinuation?.resume(returning: false)
                self.loadContinuation = nil
                self.transition(to: .paused)
                self.onEnded?()
            }
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor in
                guard let self, self.itemID == id else { return }
                self.fail(error ?? NSError(domain: "Coda.AVPlayerDeck", code: -2), id: id)
            }
        }
    }

    private func finishInitialSeek(id: UUID) {
        guard itemID == id else { return }
        playerItem?.preferredForwardBufferDuration = steadyBufferDuration
        let target = initialSeek ?? 0
        initialSeek = nil
        let complete: @MainActor () -> Void = { [weak self] in
            guard let self, self.itemID == id else { return }
            self.isSeeking = false
            if self.wantsPlayback {
                self.player?.playImmediately(atRate: self.playbackRate)
                self.transition(to: .playing)
            } else {
                self.transition(to: .paused)
            }
            self.loadContinuation?.resume(returning: true)
            self.loadContinuation = nil
        }
        if target > 0 {
            player?.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                         toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                Task { @MainActor in complete() }
            }
        } else {
            complete()
        }
    }

    private func fail(_ error: Error, id: UUID) {
        guard itemID == id else { return }
        self.error = error
        isSeeking = false
        wantsPlayback = false
        transition(to: .paused)
        loadContinuation?.resume(returning: false)
        loadContinuation = nil
        onFailure?(error)
    }
}

#endif
