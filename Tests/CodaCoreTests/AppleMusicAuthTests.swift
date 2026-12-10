import Foundation
import Testing
@testable import CodaCore

@Suite("Apple Music web auth")
struct AppleMusicAuthTests {
    private static func makeJWT(header: [String: Any], payload: [String: Any], sig: String = "0123456789abcdef") throws -> String {
        func b64url(_ obj: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        return "\(try b64url(header)).\(try b64url(payload)).\(sig)"
    }

    @Test func normalizeUserTokenExtractsFromRawHeaderAndCookieStrings() {
        let token = "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/==_token_value_1234567890"
        #expect(AppleMusicAuth.normalizeUserToken(token) == token)
        #expect(AppleMusicAuth.normalizeUserToken("\"\(token)\"") == token)
        #expect(AppleMusicAuth.normalizeUserToken("media-user-token=\"AbC123%2Bx%2Fy%3D%3D\";") == "AbC123+x/y==")
        #expect(AppleMusicAuth.normalizeUserToken("Cookie: geo=CN; itvt=foo; media-user-token=TokenVal%2B1%3D; other=bar") == "TokenVal+1=")
        #expect(AppleMusicAuth.normalizeUserToken("COOKIE: media-user-token=TokenVal456==") == "TokenVal456==")
        #expect(AppleMusicAuth.normalizeUserToken("Media-User-Token: TokenHeader789==") == "TokenHeader789==")
        #expect(AppleMusicAuth.normalizeUserToken("   \n\t  ").isEmpty)
    }

    @Test func looksLikeMediaUserTokenAndMaskPreview() {
        let valid = String(repeating: "A", count: 60) + "=="
        #expect(AppleMusicAuth.looksLikeMediaUserToken(valid))
        #expect(AppleMusicAuth.looksLikeMediaUserToken("Cookie: media-user-token=\(valid); other=1"))
        #expect(!AppleMusicAuth.looksLikeMediaUserToken("too-short"))
        #expect(!AppleMusicAuth.looksLikeMediaUserToken("has spaces " + String(repeating: "a", count: 60)))

        #expect(AppleMusicAuth.maskUserTokenPreview("1234567890abcdefghijklmno") == "1234567890••••••••jklmno")
        #expect(AppleMusicAuth.maskUserTokenPreview("shortToken") == "shor••••")
        #expect(AppleMusicAuth.maskUserTokenPreview("").isEmpty)
    }

    @Test func extractBundlePathsAndBestDeveloperTokenScoring() throws {
        let html = """
        <script type="module" crossorigin src="/assets/index-abc123.js"></script>
        <script type="module" src="/assets/index-abc123.js"></script>
        <script type="module" src="https://music.apple.com/assets/index.legacy-999.js"></script>
        """
        #expect(AppleMusicAuth.extractBundlePaths(from: html) == ["/assets/index-abc123.js", "/assets/index.legacy-999.js"])

        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let expired = try Self.makeJWT(
            header: ["alg": "ES256", "kid": "WebPlayKid", "typ": "JWT"],
            payload: ["iss": "AMPWebPlay", "exp": 1_750_000_030]
        )
        let generic = try Self.makeJWT(
            header: ["alg": "HS256", "typ": "JWT"],
            payload: ["iss": "OtherService", "exp": 1_760_000_000]
        )
        let preferred = try Self.makeJWT(
            header: ["alg": "ES256", "kid": "WebPlayKid", "typ": "JWT"],
            payload: ["iss": "AMPWebPlay", "exp": 1_760_000_000]
        )

        let bundle = "const a='\(expired)';const b='\(generic)';const c='\(preferred)';"
        let picked = try #require(AppleMusicAuth.extractBestDeveloperToken(from: bundle, now: now))
        #expect(picked.token == preferred)
        #expect(picked.kid == "WebPlayKid")
        #expect(picked.exp == 1_760_000_000)
    }

    @Test func webLoginSessionPureHelpers() throws {
        #expect(AppleMusicWebLoginSession.loginURL(storefront: "JP")?.absoluteString == "https://music.apple.com/jp/home")
        #expect(AppleMusicWebLoginSession.loginURL(storefront: "invalid-sf")?.absoluteString == "https://music.apple.com/cn/home")

        #expect(AppleMusicWebLoginSession.isAllowedNavigationURL(URL(string: "https://music.apple.com/cn/home")!))
        #expect(AppleMusicWebLoginSession.isAllowedNavigationURL(URL(string: "https://idmsa.apple.com/auth")!))
        #expect(!AppleMusicWebLoginSession.isAllowedNavigationURL(URL(string: "musics://music.apple.com/cn/home")!))
        #expect(!AppleMusicWebLoginSession.isAllowedNavigationURL(URL(string: "music://music.apple.com/cn/home")!))
        #expect(!AppleMusicWebLoginSession.isAllowedNavigationURL(URL(string: "itmss://itunes.apple.com")!))

        #expect(AppleMusicWebLoginSession.storefrontFromURL(URL(string: "https://music.apple.com/us/library/songs")) == "us")
        #expect(AppleMusicWebLoginSession.storefrontFromURL(URL(string: "https://example.com/us/home")) == nil)

        let rawToken = String(repeating: "B", count: 64)
        let poll = try #require(AppleMusicWebLoginSession.parseMusicKitPollJSON(
            #"{"ready":true,"authorized":true,"storefront":"jp","userToken":"\#(rawToken)"}"#
        ))
        #expect(poll.ready && poll.authorized)
        #expect(poll.storefront == "jp")
        #expect(poll.userToken == rawToken)

        let amCookie = try #require(HTTPCookie(properties: [
            .domain: ".music.apple.com",
            .path: "/",
            .name: "media-user-token",
            .value: rawToken,
            .secure: "TRUE",
        ]))
        let foreignCookie = try #require(HTTPCookie(properties: [
            .domain: "evil.example.com",
            .path: "/",
            .name: "media-user-token",
            .value: String(repeating: "X", count: 64),
        ]))
        #expect(AppleMusicWebLoginSession.extractMediaUserToken(from: [foreignCookie]) == nil)
        #expect(AppleMusicWebLoginSession.extractMediaUserToken(from: [foreignCookie, amCookie]) == rawToken)

        // AM-Light 1.5s isAuthorized settle gate
        #expect(!AppleMusicWebLoginSession.shouldFinishLogin(authorized: false, hasValidToken: true, authorizedDuration: 5.0, manualCheck: false))
        #expect(!AppleMusicWebLoginSession.shouldFinishLogin(authorized: false, hasValidToken: true, authorizedDuration: 5.0, manualCheck: true))
        #expect(!AppleMusicWebLoginSession.shouldFinishLogin(authorized: true, hasValidToken: false, authorizedDuration: 5.0, manualCheck: true))
        #expect(!AppleMusicWebLoginSession.shouldFinishLogin(authorized: true, hasValidToken: true, authorizedDuration: 0.6, manualCheck: false))
        #expect(AppleMusicWebLoginSession.shouldFinishLogin(authorized: true, hasValidToken: true, authorizedDuration: 1.5, manualCheck: false))
        #expect(AppleMusicWebLoginSession.shouldFinishLogin(authorized: true, hasValidToken: true, authorizedDuration: 0.2, manualCheck: true))
    }

    @Test func membershipAndAccountIdentifiers() {
        #expect(MusicMembership.appleMusic(subscriptionActive: true) == .appleMusicSubscriber)
        #expect(MusicMembership.appleMusic(subscriptionActive: true).isMember)
        #expect(MusicMembership.appleMusic(subscriptionActive: false) == .none)
        #expect(!MusicMembership.appleMusic(subscriptionActive: false).isMember)
        #expect(MusicMembership.appleMusic(subscriptionActive: nil) == .unknown)

        let tok = String(repeating: "Z", count: 64)
        let id1 = AppleMusicAuth.accountIdentifier(for: tok, storefront: "us", profileID: nil)
        let id2 = AppleMusicAuth.accountIdentifier(for: tok, storefront: "us", profileID: "me")
        #expect(id1 == id2)
        #expect(id1.hasPrefix("us-"))
        #expect(AppleMusicAuth.accountIdentifier(for: tok, storefront: "us", profileID: "social-42") == "social-42")
        #expect(AppleMusicAuth.defaultNickname(storefront: "jp") == "Apple Music (JP)")
    }

    @Test func ampURLValidationRejectsNonAppleHosts() throws {
        #expect(try AppleMusicAuth.buildAMPURL(path: "v1/me/account?meta=subscription").absoluteString == "https://amp-api.music.apple.com/v1/me/account?meta=subscription")
        #expect(try AppleMusicAuth.buildAMPURL(path: "/v1/me/recommendations").absoluteString == "https://amp-api.music.apple.com/v1/me/recommendations")
        #expect(throws: AppleMusicError.invalidResponse) {
            _ = try AppleMusicAuth.buildAMPURL(path: "https://evil.example.com/v1/me/account")
        }
        #expect(throws: AppleMusicError.invalidResponse) {
            _ = try AppleMusicAuth.buildAMPURL(path: "   ")
        }
    }

    @MainActor @Test func verifyRefreshesDevTokenOn401AndDetectsSubscription() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let staleJWT = try Self.makeJWT(
            header: ["alg": "ES256", "kid": "WebPlayKid", "typ": "JWT"],
            payload: ["iss": "AMPWebPlay", "exp": 1_760_000_000],
            sig: "stale_signature_0001"
        )
        let freshJWT = try Self.makeJWT(
            header: ["alg": "ES256", "kid": "WebPlayKid", "typ": "JWT"],
            payload: ["iss": "AMPWebPlay", "exp": 1_760_000_999],
            sig: "fresh_signature_0002"
        )
        let userToken = String(repeating: "T", count: 64)

        let counters = AppleMusicTestCounters()

        let config = URLSessionConfiguration.ephemeral
        let handlerID = UUID().uuidString
        config.httpAdditionalHeaders = ["X-Test-Handler": handlerID]
        config.protocolClasses = [AppleMusicMockURLProtocol.self]

        AppleMusicMockURLProtocol.register(id: handlerID) { request in
            let url = request.url!
            if url.host == "music.apple.com", url.path.hasSuffix("/browse") {
                return (200, Data(#"<script src="/assets/index-test.js"></script>"#.utf8))
            }
            if url.host == "music.apple.com", url.path == "/assets/index-test.js" {
                let count = counters.incrementJSFetch()
                let jwt = count == 1 ? staleJWT : freshJWT
                return (200, Data("window.__DEV='\(jwt)';".utf8))
            }
            if url.host == "amp-api.music.apple.com", url.path == "/v1/me/account" {
                #expect(request.value(forHTTPHeaderField: "Media-User-Token") == userToken)
                #expect(request.value(forHTTPHeaderField: "Origin") == "https://music.apple.com")
                let attempt = counters.incrementAccountAttempt()
                if attempt == 1 {
                    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(staleJWT)")
                    return (401, Data(#"{"errors":[{"title":"Unauthorized"}]}"#.utf8))
                }
                #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(freshJWT)")
                let body = #"{"data":[{"attributes":{"storefront":{"id":"jp"},"active":true}}],"meta":{"subscription":{"active":true,"storefront":"jp"}}}"#
                return (200, Data(body.utf8))
            }
            if url.host == "amp-api.music.apple.com", url.path == "/v1/me/social/profile" {
                return (404, Data())
            }
            return (404, Data())
        }
        defer { AppleMusicMockURLProtocol.unregister(id: handlerID) }

        let store = AppleMusicDeveloperTokenStore(configuration: config, cacheURL: nil, now: { now })
        let auth = AppleMusicAuth(configuration: config, persistsSession: false, developerTokenStore: store)

        let authenticated = try await auth.authenticate(rawToken: "Cookie: media-user-token=\(userToken); other=1", storefrontHint: "cn")
        #expect(authenticated.result.userTokenValid)
        #expect(authenticated.result.detectedStorefront == "jp")
        #expect(authenticated.result.subscriptionActive == true)
        #expect(authenticated.result.membership == .appleMusicSubscriber)
        #expect(authenticated.nickname == "Apple Music (JP)")
        #expect(authenticated.credentials["storefront"] == "jp")
        #expect(authenticated.credentials["media_user_token"] == userToken)
        #expect(counters.jsFetchCount == 2)
        #expect(counters.accountAttempts == 2)

        try auth.restore(authenticated.credentials)
        #expect(auth.isLoggedIn)
        #expect(auth.storefront == "jp")
        #expect(auth.mediaUserToken == userToken)
        try auth.logout()
        #expect(!auth.isLoggedIn)
    }

    @MainActor @Test func verifyFallsBackToRecommendationsWhenAccountEndpointRestricted() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let jwt = try Self.makeJWT(
            header: ["alg": "ES256", "kid": "WebPlayKid", "typ": "JWT"],
            payload: ["iss": "AMPWebPlay", "exp": 1_760_000_000]
        )
        let userToken = String(repeating: "R", count: 64)

        let config = URLSessionConfiguration.ephemeral
        let handlerID = UUID().uuidString
        config.httpAdditionalHeaders = ["X-Test-Handler": handlerID]
        config.protocolClasses = [AppleMusicMockURLProtocol.self]

        AppleMusicMockURLProtocol.register(id: handlerID) { request in
            let url = request.url!
            if url.host == "music.apple.com", url.path.hasSuffix("/browse") {
                return (200, Data(#"<script src="/assets/index-fallback.js"></script>"#.utf8))
            }
            if url.host == "music.apple.com", url.path == "/assets/index-fallback.js" {
                return (200, Data("const t='\(jwt)';".utf8))
            }
            if url.host == "amp-api.music.apple.com", url.path == "/v1/me/account" {
                return (403, Data(#"{"errors":[{"title":"Forbidden"}]}"#.utf8))
            }
            if url.host == "amp-api.music.apple.com", url.path == "/v1/me/recommendations" {
                return (200, Data(#"{"data":[]}"#.utf8))
            }
            return (404, Data())
        }
        defer { AppleMusicMockURLProtocol.unregister(id: handlerID) }

        let store = AppleMusicDeveloperTokenStore(configuration: config, cacheURL: nil, now: { now })
        let auth = AppleMusicAuth(configuration: config, persistsSession: false, developerTokenStore: store)
        let result = try await auth.verify(userToken: userToken, storefrontHint: "us")
        #expect(result.developerTokenValid)
        #expect(result.userTokenValid)
        #expect(result.detectedStorefront == "us")
        #expect(result.subscriptionActive == nil)
        #expect(result.membership == .unknown)
    }

    @MainActor @Test func verifyReportsInvalidWhenBothEndpointsRejectUserToken() async throws {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let jwt = try Self.makeJWT(
            header: ["alg": "ES256", "kid": "WebPlayKid", "typ": "JWT"],
            payload: ["iss": "AMPWebPlay", "exp": 1_760_000_000]
        )
        let userToken = String(repeating: "E", count: 64)

        let config = URLSessionConfiguration.ephemeral
        let handlerID = UUID().uuidString
        config.httpAdditionalHeaders = ["X-Test-Handler": handlerID]
        config.protocolClasses = [AppleMusicMockURLProtocol.self]

        AppleMusicMockURLProtocol.register(id: handlerID) { request in
            let url = request.url!
            if url.host == "music.apple.com", url.path.hasSuffix("/browse") {
                return (200, Data(#"<script src="/assets/index-invalid.js"></script>"#.utf8))
            }
            if url.host == "music.apple.com", url.path == "/assets/index-invalid.js" {
                return (200, Data("const t='\(jwt)';".utf8))
            }
            return (401, Data(#"{"errors":[{"title":"Invalid Token","detail":"Expired"}]}"#.utf8))
        }
        defer { AppleMusicMockURLProtocol.unregister(id: handlerID) }

        let store = AppleMusicDeveloperTokenStore(configuration: config, cacheURL: nil, now: { now })
        let auth = AppleMusicAuth(configuration: config, persistsSession: false, developerTokenStore: store)
        let validity = await auth.validity(credentials: ["userid": "cn-1234567890ab", "media_user_token": userToken, "storefront": "cn"])
        #expect(validity == .invalid)
    }

    @MainActor @Test func loginTransferAcceptsAppleMusicAccounts() throws {
        let token = String(repeating: "M", count: 64)
        let account = MusicAccount(
            id: "appleMusic:cn-abcdef123456",
            provider: .appleMusic,
            userID: "cn-abcdef123456",
            nickname: "Apple Music (CN)",
            credentials: ["userid": "cn-abcdef123456", "media_user_token": token, "storefront": "cn", "nickname": "Apple Music (CN)"]
        )
        let transfer = MusicAccountManager.LoginTransfer(format: "coda-login", version: 1, accounts: [account])
        let json = String(decoding: try JSONEncoder().encode(transfer), as: UTF8.self)
        let decoded = try MusicAccountManager.decodeLoginTransfer(json)
        #expect(decoded.accounts.count == 1)
        #expect(decoded.accounts[0].provider == .appleMusic)
        #expect(AppleMusicAuth.validSession(decoded.accounts[0].credentials))
    }

    @Test func serviceCatalogExposesFullAppleMusicCapabilities() {
        let supported: Set<MusicServiceFeature> = [
            .login, .profile,
            .recommendedPlaylists, .recommendedSongs, .dailySongs, .newAlbums,
            .toplists, .toplistSongs, .playlistDetail, .songDetails,
            .userPlaylists, .likedSongs, .favoriteChanges, .collectionAlbums, .collectionArtists,
            .searchSongs, .searchArtists, .searchAlbums, .searchPlaylists, .searchSuggestions,
            .albumDetail, .artistDetail, .artistAlbums,
            .playback, .lyrics,
            .playlistCreation, .playlistTrackAddition, .playlistSubscriptions, .recentPlays,
        ]
        for feature in MusicServiceFeature.allCases {
            #expect(MusicProvider.appleMusic.supports(feature) == supported.contains(feature), "Feature \(feature)")
        }
        #expect(MusicProvider.appleMusic.homeModules == [.discovery(.playlists), .discovery(.trending), .albums])
        #expect(MusicProvider.appleMusic.homeDiscoverySlots == [.playlists, .trending])
    }
}

private final class AppleMusicTestCounters: @unchecked Sendable {
    private let lock = NSLock()
    private var jsFetches = 0
    private var accountTries = 0

    var jsFetchCount: Int { lock.withLock { jsFetches } }
    var accountAttempts: Int { lock.withLock { accountTries } }

    func incrementJSFetch() -> Int {
        lock.withLock { jsFetches += 1; return jsFetches }
    }

    func incrementAccountAttempt() -> Int {
        lock.withLock { accountTries += 1; return accountTries }
    }
}

private final class AppleMusicMockURLProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(id: String, handler: @escaping Handler) {
        lock.withLock { handlers[id] = handler }
    }

    static func unregister(id: String) {
        lock.withLock { _ = handlers.removeValue(forKey: id) }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let id = request.value(forHTTPHeaderField: "X-Test-Handler"),
              let handler = Self.lock.withLock({ Self.handlers[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let (status, body) = handler(request)
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
