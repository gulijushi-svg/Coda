import Foundation
import Testing
@testable import CodaCore

@Suite("Apple Music web player")
struct AppleMusicWebPlayerTests {
    private static func makeTrack(source: ProviderSongSource, id: Int = 42, duration: TimeInterval = 240) -> Track {
        let ref: AppleMusicTrackReference? = source == .appleMusic
            ? AppleMusicTrackReference(
                songID: "1440857781",
                catalogID: "1440857781",
                libraryID: "i.abc123",
                albumID: "1440857780",
                artists: nil,
                previewURL: "https://audio-ssl.itunes.apple.com/preview.m4a",
                storefront: "cn",
                audioTraits: ["lossless"]
            )
            : nil
        let song = ProviderSong(
            id: id,
            name: "Test Song",
            artists: "Test Artist",
            album: "Test Album",
            coverURL: nil,
            duration: duration,
            source: source,
            appleMusic: ref
        )
        return Track(id: -id, song: song, artists: [], album: AlbumRef(id: 0, name: "Test Album", picUrl: nil))
    }

    @Test func playbackStateResolvesNamesAndMusicKitV3Codes() {
        #expect(AppleMusicWebPlaybackState.resolve(stateName: "playing", rawCode: 0) == .playing)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: "COMPLETED", rawCode: 9) == .completed)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: "waiting", rawCode: nil) == .waiting)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: nil, rawCode: 2) == .playing)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: nil, rawCode: 5) == .ended)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: nil, rawCode: 8) == .waiting)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: nil, rawCode: 9) == .stalled)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: nil, rawCode: 10) == .completed)
        #expect(AppleMusicWebPlaybackState.resolve(stateName: "unknown", rawCode: 999) == .none)

        #expect(AppleMusicWebPlaybackState.playing.isPlaying)
        #expect(!AppleMusicWebPlaybackState.paused.isPlaying)
        #expect(AppleMusicWebPlaybackState.loading.isBuffering)
        #expect(AppleMusicWebPlaybackState.seeking.isBuffering)
        #expect(AppleMusicWebPlaybackState.waiting.isBuffering)
        #expect(AppleMusicWebPlaybackState.stalled.isBuffering)
        #expect(!AppleMusicWebPlaybackState.playing.isBuffering)
        #expect(AppleMusicWebPlaybackState.ended.isTerminal)
        #expect(AppleMusicWebPlaybackState.completed.isTerminal)
        #expect(!AppleMusicWebPlaybackState.stopped.isTerminal)
    }

    @Test func playerURLNormalizesStorefront() {
        #expect(AppleMusicWebPlayer.playerURL(storefront: "US")?.absoluteString == "https://music.apple.com/us/search")
        #expect(AppleMusicWebPlayer.playerURL(storefront: " jp ")?.absoluteString == "https://music.apple.com/jp/search")
        #expect(AppleMusicWebPlayer.playerURL(storefront: "bad-storefront")?.absoluteString == "https://music.apple.com/cn/search")
    }

    @Test func candidatePlaybackIDsPrioritizeCatalogAndDeduplicate() {
        let ref = AppleMusicTrackReference(
            songID: "1440857781",
            catalogID: "1440857781",
            libraryID: "i.lib999",
            albumID: nil,
            artists: nil,
            previewURL: nil,
            storefront: "cn",
            audioTraits: nil
        )
        #expect(AppleMusicWebPlayer.candidatePlaybackIDs(for: ref) == ["1440857781", "i.lib999"])
        #expect(
            AppleMusicWebPlayer.candidatePlaybackIDs(for: ref, resolvedCatalogID: " 1999999 ")
                == ["1999999", "1440857781", "i.lib999"]
        )

        let libraryOnly = AppleMusicTrackReference(
            songID: "i.onlyLib",
            catalogID: nil,
            libraryID: "i.onlyLib",
            albumID: nil,
            artists: nil,
            previewURL: nil,
            storefront: "cn",
            audioTraits: nil
        )
        #expect(AppleMusicWebPlayer.candidatePlaybackIDs(for: libraryOnly) == ["i.onlyLib"])
        #expect(AppleMusicWebPlayer.candidatePlaybackIDs(for: nil).isEmpty)
    }

    @Test func previewOnlyDetectionDistinguishes30sPreviewsFromShortTracks() {
        // Unauthorized is always preview-only.
        #expect(AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: false, playbackDuration: 240, expectedDuration: 240))
        // Full track streaming at 240s.
        #expect(!AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: true, playbackDuration: 240, expectedDuration: 242))
        // Unsubscribed/region-locked 240s song serving a 30s preview.
        #expect(AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: true, playbackDuration: 30.0, expectedDuration: 240))
        #expect(AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: true, playbackDuration: 29.9, expectedDuration: 180))
        // Legitimate 28s interlude track is NOT a preview.
        #expect(!AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: true, playbackDuration: 28.0, expectedDuration: 28.0))
        // Duration not yet reported while priming is NOT flagged as preview.
        #expect(!AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: true, playbackDuration: 0, expectedDuration: 240))
        // Explicit MusicKit preview item flag is always detected.
        #expect(AppleMusicWebPlayer.isLikelyPreviewOnly(authorized: true, playbackDuration: 0, expectedDuration: 240, isPreviewItem: true))
    }

    @Test func storefrontPathAndPreviewDiagnosticsClassifyRootCauses() {
        #expect(AppleMusicWebPlayer.storefrontFromPath("/us/home") == "us")
        #expect(AppleMusicWebPlayer.storefrontFromPath("/JP/search") == "jp")
        #expect(AppleMusicWebPlayer.storefrontFromPath("/") == nil)
        #expect(AppleMusicWebPlayer.storefrontFromPath(nil) == nil)

        let unauthSnap = AppleMusicWebSnapshot(
            ready: true, authorized: false, storefront: "cn", state: .playing,
            position: 1, playbackDuration: 30, metadataDuration: 240, volume: 1,
            itemID: "1", error: nil, urlPath: "/cn/search", hasToken: false, isPreviewItem: true, drmSupported: true
        )
        #expect(AppleMusicWebPlayer.previewDiagnosticMessage(snapshot: unauthSnap, expectedDuration: 240, accountStorefront: "cn").contains("auth=false"))

        let noDRMSnap = AppleMusicWebSnapshot(
            ready: true, authorized: true, storefront: "cn", state: .playing,
            position: 1, playbackDuration: 30, metadataDuration: 240, volume: 1,
            itemID: "1", error: nil, urlPath: "/cn/search", hasToken: true, isPreviewItem: true, drmSupported: false
        )
        #expect(AppleMusicWebPlayer.previewDiagnosticMessage(snapshot: noDRMSnap, expectedDuration: 240, accountStorefront: "cn").contains("drm=off"))

        let mismatchSnap = AppleMusicWebSnapshot(
            ready: true, authorized: true, storefront: "us", state: .playing,
            position: 1, playbackDuration: 30, metadataDuration: 240, volume: 1,
            itemID: "1", error: nil, urlPath: "/cn/search", hasToken: true, isPreviewItem: true, drmSupported: true
        )
        #expect(AppleMusicWebPlayer.previewDiagnosticMessage(snapshot: mismatchSnap, expectedDuration: 240, accountStorefront: "us").contains("地区不匹配"))

        let genericSnap = AppleMusicWebSnapshot(
            ready: true, authorized: true, storefront: "jp", state: .playing,
            position: 1, playbackDuration: 30, metadataDuration: 240, volume: 1,
            itemID: "1", error: nil, urlPath: "/jp/search", hasToken: true, isPreviewItem: false, drmSupported: true
        )
        let msg = AppleMusicWebPlayer.previewDiagnosticMessage(snapshot: genericSnap, expectedDuration: 240, accountStorefront: "jp")
        #expect(msg.contains("JP"))
        #expect(msg.contains("drm=on"))
        #expect(msg.contains("30s/240s"))
    }

    @Test func trackEndDetectionGuardsAgainstStartupTransitions() {
        // Never fire before the track actually played.
        #expect(!AppleMusicWebPlayer.didReachTrackEnd(state: .ended, hasObservedPlaying: false, position: 0, duration: 240))
        #expect(!AppleMusicWebPlayer.didReachTrackEnd(state: .completed, hasObservedPlaying: false, position: 0, duration: 240))
        #expect(!AppleMusicWebPlayer.didReachTrackEnd(state: .stopped, hasObservedPlaying: false, position: 240, duration: 240))

        // Terminal states after playback began.
        #expect(AppleMusicWebPlayer.didReachTrackEnd(state: .ended, hasObservedPlaying: true, position: 239.5, duration: 240))
        #expect(AppleMusicWebPlayer.didReachTrackEnd(state: .completed, hasObservedPlaying: true, position: 240, duration: 240))

        // Single-item queue stopping right at EOF.
        #expect(AppleMusicWebPlayer.didReachTrackEnd(state: .stopped, hasObservedPlaying: true, position: 239.1, duration: 240))
        // Mid-song pause or stop must not trigger end-of-track.
        #expect(!AppleMusicWebPlayer.didReachTrackEnd(state: .paused, hasObservedPlaying: true, position: 60, duration: 240))
        #expect(!AppleMusicWebPlayer.didReachTrackEnd(state: .stopped, hasObservedPlaying: true, position: 60, duration: 240))
    }

    @Test func snapshotAndPlayCommandJSONParsing() throws {
        let snapshotJSON = #"""
        {"ready":true,"authorized":true,"storefront":"cn","state":2,"stateName":"playing","pos":42.5,"playbackDur":238.4,"metaDur":239.0,"vol":0.85,"itemId":"1440857781","urlPath":"/cn/search","hasToken":true,"isPreviewItem":false,"drmSupported":true}
        """#
        let snap = try #require(AppleMusicWebPlayer.parseSnapshotJSON(snapshotJSON))
        #expect(snap.ready)
        #expect(snap.authorized)
        #expect(snap.storefront == "cn")
        #expect(snap.state == .playing)
        #expect(snap.position == 42.5)
        #expect(snap.playbackDuration == 238.4)
        #expect(snap.metadataDuration == 239.0)
        #expect(snap.effectiveDuration == 238.4)
        #expect(snap.itemID == "1440857781")
        #expect(snap.urlPath == "/cn/search")
        #expect(snap.hasToken)
        #expect(!snap.isPreviewItem)
        #expect(snap.drmSupported == true)

        let okPlayJSON = #"""
        {"ok":true,"authorized":true,"storefront":"jp","state":2,"stateName":"playing","pos":0.0,"playbackDur":0,"metaDur":210.0,"itemId":"12345"}
        """#
        let okRes = try #require(AppleMusicWebPlayer.parsePlayCommandJSON(okPlayJSON))
        #expect(okRes.ok)
        #expect(okRes.snapshot?.effectiveDuration == 210.0)
        #expect(okRes.snapshot?.storefront == "jp")

        let unauthJSON = #"{"ok":false,"code":"NOT_AUTHORIZED","error":"MusicKit not authorized"}"#
        let unauth = try #require(AppleMusicWebPlayer.parsePlayCommandJSON(unauthJSON))
        #expect(!unauth.ok)
        #expect(unauth.code == "NOT_AUTHORIZED")
        #expect(unauth.snapshot == nil)

        #expect(AppleMusicWebPlayer.parseSnapshotJSON("not json") == nil)
        #expect(AppleMusicWebPlayer.parsePlayCommandJSON("not json") == nil)
    }

    @Test func anchoredClockHandlesOnsetJitterAndSeekSuppression() {
        var clock = AppleMusicWebClock()
        clock.reset(position: 0, duration: 200)

        // Startup zero while FairPlay primes: must NOT extrapolate ahead of 0.
        clock.applySnapshot(state: .playing, position: 0, duration: 200, now: 100.0)
        #expect(clock.currentPosition(now: 100.8) == 0)

        // Audio onset at pos = 0.3s anchors and interpolates smoothly.
        clock.applySnapshot(state: .playing, position: 0.3, duration: 200, now: 101.0)
        #expect(abs(clock.currentPosition(now: 101.5) - 0.8) < 0.001)

        // Micro backward jitter (0.1s behind projected 0.8s) is suppressed.
        clock.applySnapshot(state: .playing, position: 0.7, duration: 200, now: 101.5)
        #expect(abs(clock.currentPosition(now: 101.5) - 0.8) < 0.001)

        // Seek to 90s immediately moves playhead and suppresses stale pre-seek snapshots.
        clock.noteSeek(to: 90.0, isPlaying: true, now: 102.0)
        #expect(abs(clock.currentPosition(now: 102.1) - 90.1) < 0.001)
        clock.applySnapshot(state: .playing, position: 1.5, duration: 200, now: 102.3)
        #expect(abs(clock.currentPosition(now: 102.3) - 90.3) < 0.001)

        // Once MusicKit reports near the seek target, seek settles cleanly.
        clock.applySnapshot(state: .playing, position: 90.4, duration: 200, now: 102.4)
        #expect(abs(clock.currentPosition(now: 102.9) - 90.9) < 0.001)

        // Pausing freezes the clock.
        clock.setPlaying(false, now: 103.0)
        #expect(abs(clock.currentPosition(now: 110.0) - 91.0) < 0.001)

        // Terminal state clamps to full duration.
        clock.applySnapshot(state: .completed, position: 199.5, duration: 200, now: 111.0)
        #expect(clock.currentPosition(now: 112.0) == 200)
    }

    @Test func dataStorePureHelpersBuildCookieAndMatchAppleDomains() throws {
        let validToken = String(repeating: "A", count: 64)
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let cookie = try #require(AppleMusicWebDataStore.makeMediaUserTokenCookie(token: validToken, now: now))
        #expect(cookie.name == "media-user-token")
        #expect(cookie.value == validToken)
        #expect(cookie.domain == ".music.apple.com")
        #expect(cookie.path == "/")
        #expect(cookie.isSecure)
        #expect(AppleMusicWebDataStore.makeMediaUserTokenCookie(token: "short", now: now) == nil)

        #expect(AppleMusicWebDataStore.isAppleMusicRecordName("music.apple.com"))
        #expect(AppleMusicWebDataStore.isAppleMusicRecordName("apple.com"))
        #expect(AppleMusicWebDataStore.isAppleMusicRecordName("mzstatic.com"))
        #expect(AppleMusicWebDataStore.isAppleMusicCookieDomain(".music.apple.com"))
        #expect(!AppleMusicWebDataStore.isAppleMusicRecordName("example.com"))
        #expect(!AppleMusicWebDataStore.isAppleMusicCookieDomain(".evil-apple.com"))
    }

    @Test func routingPrefersAppleMusicWebPlayerWhenSignedInUnlessThirdPartyWithCustomSources() {
        #expect(PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .appleMusic, isAppleMusicSignedIn: true, sourcePreference: .auto
        ))
        #expect(PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .appleMusic, isAppleMusicSignedIn: true, sourcePreference: .official
        ))
        // `.thirdParty` without any enabled custom sources still uses AppleMusicWebPlayer (never drops to 30s preview).
        #expect(PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .appleMusic, isAppleMusicSignedIn: true, sourcePreference: .thirdParty, hasEnabledCustomSources: false
        ))
        // `.thirdParty` with enabled custom sources respects the user's explicit third-party override.
        #expect(!PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .appleMusic, isAppleMusicSignedIn: true, sourcePreference: .thirdParty, hasEnabledCustomSources: true
        ))
        #expect(!PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .appleMusic, isAppleMusicSignedIn: false, sourcePreference: .auto
        ))
        #expect(!PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .netease, isAppleMusicSignedIn: true, sourcePreference: .auto
        ))
        #expect(!PlaybackSourceResolver.shouldUseAppleMusicWebPlayer(
            provider: .qq, isAppleMusicSignedIn: true, sourcePreference: .official
        ))
    }

    @Test @MainActor func autoSourcePreferenceProtectsFullLengthAppleMusicPlayback() {
        let amTrack = Self.makeTrack(source: .appleMusic)
        let qqTrack = Self.makeTrack(source: .qq)

        #expect(AutoSourcePreference.shouldSkipAutoPreference(for: amTrack, isTrial: false))
        #expect(!AutoSourcePreference.shouldSkipAutoPreference(for: amTrack, isTrial: true))
        #expect(!AutoSourcePreference.shouldSkipAutoPreference(for: qqTrack, isTrial: false))
    }

    @Test @MainActor func queuePrefetcherSkipsAppleMusicPreviewLookup() async throws {
        let amTrack = Self.makeTrack(source: .appleMusic)
        let source = try await QueuePrefetcher.resolveSongURL(track: amTrack, quality: AudioQuality.exhigh.rawValue)
        #expect(source == nil)
    }
}
