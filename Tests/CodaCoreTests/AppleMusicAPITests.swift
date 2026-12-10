import Foundation
import Testing
@testable import CodaCore

@Suite("Apple Music API and TTML lyrics")
struct AppleMusicAPITests {
    private static func makeJWT(exp: Int = 1_900_000_000) throws -> String {
        func b64url(_ obj: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
            return data.base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }
        let header: [String: Any] = ["alg": "ES256", "kid": "TestKid", "typ": "JWT"]
        let payload: [String: Any] = ["iss": "AMPWebPlay", "exp": exp]
        return "\(try b64url(header)).\(try b64url(payload)).0123456789abcdef"
    }

    @MainActor
    private static func makeClient(
        loggedIn: Bool = true,
        storefront: String = "cn",
        handler: @escaping @Sendable (URLRequest) -> (Int, Data)
    ) throws -> (api: AppleMusicAPI, cleanup: () -> Void) {
        let handlerID = UUID().uuidString
        let jwt = try makeJWT()
        AppleMusicAPIMockURLProtocol.register(id: handlerID) { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("music.apple.com/") && url.hasSuffix("/browse") {
                return (200, Data(#"<script type="module" src="/assets/index-test.js"></script>"#.utf8))
            }
            if url.contains("/assets/index-test.js") {
                return (200, Data("const t='\(jwt)';".utf8))
            }
            return handler(request)
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppleMusicAPIMockURLProtocol.self]
        config.httpAdditionalHeaders = ["X-AM-API-Test": handlerID]
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let store = AppleMusicDeveloperTokenStore(configuration: config, cacheURL: nil, now: { now })
        let auth = AppleMusicAuth(configuration: config, persistsSession: false, developerTokenStore: store)
        if loggedIn {
            try auth.restore([
                "userid": "\(storefront)-testuser0001",
                "media_user_token": String(repeating: "T", count: 64),
                "storefront": storefront,
                "nickname": "Apple Music (CN)",
            ])
        }
        return (AppleMusicAPI(auth: auth), { AppleMusicAPIMockURLProtocol.unregister(id: handlerID) })
    }

    private static func jsonData(_ object: Any) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
    }

    // MARK: - Pure TTML Syllable Lyrics Parser

    @Test func ttmlTimestampParsingCoversAllClockFormats() {
        #expect(AppleMusicTTMLParser.parseTimestampMS("01:02:03.450") == 3_723_450)
        #expect(AppleMusicTTMLParser.parseTimestampMS("01:23.456") == 83_456)
        #expect(AppleMusicTTMLParser.parseTimestampMS("12.34") == 12_340)
        #expect(AppleMusicTTMLParser.parseTimestampMS("12.5s") == 12_500)
        #expect(AppleMusicTTMLParser.parseTimestampMS("850ms") == 850)
        #expect(AppleMusicTTMLParser.parseTimestampMS("") == nil)
        #expect(AppleMusicTTMLParser.parseTimestampMS(nil) == nil)
        #expect(AppleMusicTTMLParser.formatLRCTimestamp(ms: 83_450) == "[01:23.45]")
    }

    @Test func ttmlSyllableParserProducesCodaYRCAndRoundTripsThroughLyricsParser() throws {
        let ttml = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <head>
            <metadata>
              <iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
                <translations>
                  <translation type="subtitle" xml:lang="en-US">
                    <text for="L1">Hello world fallback</text>
                  </translation>
                  <translation type="subtitle" xml:lang="zh-Hans-CN">
                    <text for="L1">你好世界</text>
                  </translation>
                </translations>
                <transliterations>
                  <transliteration xml:lang="en-Latn">
                    <text for="L1">ha-lo wo-rld</text>
                  </transliteration>
                </transliterations>
              </iTunesMetadata>
            </metadata>
          </head>
          <body>
            <div>
              <p begin="00:01.000" end="00:03.500" itunes:key="L1"><span begin="00:01.000" end="00:02.000">Hello</span> <span begin="00:02.000" end="00:03.500">world</span><span ttm:role="x-bg"><span begin="00:03.000" end="00:03.400">(yeah)</span></span></p>
              <p begin="00:04.000" end="00:06.000" itunes:key="L2">
                <span begin="00:04.000" end="00:05.000">晴</span>
                <span begin="00:05.000" end="00:06.000">天</span>
                <span ttm:role="x-translation">Sunny Day</span>
                <span ttm:role="x-roman">Qing Tian</span>
              </p>
            </div>
          </body>
        </tt>
        """
        let response = try #require(AppleMusicTTMLParser.parseTTML(ttml))
        let yrc = try #require(response.yrc?.lyric)
        let lrc = try #require(response.lrc?.lyric)
        let tlyric = try #require(response.tlyric?.lyric)
        let roma = try #require(response.romalrc?.lyric)

        #expect(yrc.contains("[1000,2500](1000,1000,0)Hello (2000,1500,0)world"))
        #expect(yrc.contains("[4000,2000](4000,1000,0)晴(5000,1000,0)天"))
        #expect(!yrc.contains("yeah"))
        #expect(lrc.contains("[00:01.00]Hello world"))
        #expect(lrc.contains("[00:04.00]晴天"))
        #expect(tlyric.contains("[00:01.00]你好世界"))
        #expect(tlyric.contains("[00:04.00]Sunny Day"))
        #expect(roma.contains("[00:01.00]ha-lo wo-rld"))
        #expect(roma.contains("[00:04.00]Qing Tian"))

        // Verify Coda's native TimedLyricParser / LyricsParser round-trips the output cleanly.
        let parsed = LyricsParser.parse(response)
        #expect(!parsed.isInstrumental)
        #expect(parsed.lines.count == 2)
        #expect(parsed.lines[0].text == "Hello world")
        #expect(parsed.lines[0].words?.count == 2)
        #expect(parsed.lines[0].translation == "你好世界")
        #expect(parsed.lines[1].text == "晴天")
        #expect(parsed.lines[1].words?.map(\.text) == ["晴", "天"])
        #expect(parsed.lines[1].translation == "Sunny Day")
        #expect(parsed.timeline?.map(\.romanization) == ["ha-lo wo-rld", "Qing Tian"])

        let quality = try #require(LyricsMatching.qualityScore(response, duration: 180))
        #expect(quality > 24)

        // Japanese lyrics keep their TTML transliteration on ParsedLyrics.lines.romaji too.
        let jpTTML = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:itunes="http://music.apple.com/lyric-ttml-internal">
          <head><metadata><iTunesMetadata xmlns="http://music.apple.com/lyric-ttml-internal">
            <translations><translation xml:lang="zh-Hans-CN"><text for="L1">如果这是一场梦</text></translation></translations>
            <transliterations><transliteration xml:lang="ja-Latn"><text for="L1">yume naraba</text></transliteration></transliterations>
          </iTunesMetadata></metadata></head>
          <body><div>
            <p begin="00:01.000" end="00:03.000" itunes:key="L1"><span begin="00:01.000" end="00:02.000">夢</span><span begin="00:02.000" end="00:03.000">ならば</span></p>
          </div></body>
        </tt>
        """
        let jpParsed = LyricsParser.parse(try #require(AppleMusicTTMLParser.parseTTML(jpTTML)))
        #expect(jpParsed.lines.count == 1)
        #expect(jpParsed.lines[0].translation == "如果这是一场梦")
        #expect(jpParsed.lines[0].romaji == "yume naraba")
    }

    @Test func ttmlParseBestPrefersLocalizedSyllableOverBaseLine() throws {
        let baseLineOnly = #"<tt><body><div><p begin="00:01.000" end="00:03.000">Hello world</p></div></body></tt>"#
        let localizedSyllable = """
        <tt xmlns:ttm="http://www.w3.org/ns/ttml#metadata"><body><div>
          <p begin="00:01.000" end="00:03.000"><span begin="00:01.000" end="00:02.000">Hello</span> <span begin="00:02.000" end="00:03.000">world</span><span ttm:role="x-translation">你好世界</span></p>
        </div></body></tt>
        """
        let best = try #require(AppleMusicTTMLParser.parseBest(localizedTTML: localizedSyllable, baseTTML: baseLineOnly))
        #expect(best.yrc?.lyric?.isEmpty == false)
        #expect(best.tlyric?.lyric?.contains("你好世界") == true)
    }

    // MARK: - Pure JSON & URL Helpers

    @Test func buildNextAMPPathPreservesInitialQueryParameters() {
        let initial = "v1/me/library/playlists?include=catalog&limit=100&l=zh-Hans-CN"
        let next = "/v1/me/library/playlists?offset=100"
        let built = AppleMusicAPI.buildNextAMPPath(initialPath: initial, nextHref: next)
        #expect(built.hasPrefix("v1/me/library/playlists?"))
        #expect(built.contains("offset=100"))
        #expect(built.contains("include=catalog"))
        #expect(built.contains("limit=100"))
        #expect(built.contains("l=zh-Hans-CN"))

        let absolute = AppleMusicAPI.buildNextAMPPath(
            initialPath: initial,
            nextHref: "https://amp-api.music.apple.com/v1/me/library/playlists?offset=200&limit=50"
        )
        #expect(absolute.contains("offset=200"))
        #expect(absolute.contains("limit=50"))
        #expect(absolute.contains("include=catalog"))
    }

    @Test func pureJSONParsersDecodeCatalogAndLibraryResources() throws {
        let librarySongRaw: [String: Any] = [
            "id": "i.lib123",
            "type": "library-songs",
            "attributes": [
                "name": "晴天",
                "artistName": "周杰伦",
                "albumName": "叶惠美",
                "durationInMillis": 269_000,
                "playParams": ["catalogId": "1440899824"],
                "artwork": ["url": "https://is1-ssl.mzstatic.com/image/thumb/{w}x{h}bb.{f}"],
            ],
            "relationships": [
                "catalog": [
                    "data": [[
                        "id": "1440899824",
                        "type": "songs",
                        "attributes": [
                            "previews": [["url": "https://audio-ssl.itunes.apple.com/preview.m4a"]],
                            "audioTraits": ["lossless", "spatial"],
                        ],
                    ]],
                ],
            ],
        ]

        let song = try #require(AppleMusicAPI.parseSong(librarySongRaw, storefront: "cn"))
        #expect(song.source == .appleMusic)
        #expect(song.name == "晴天")
        #expect(song.artists == "周杰伦")
        #expect(song.album == "叶惠美")
        #expect(song.duration == 269.0)
        #expect(song.coverURL?.absoluteString == "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg")
        #expect(song.appleMusic?.catalogID == "1440899824")
        #expect(song.appleMusic?.libraryID == "i.lib123")
        #expect(song.appleMusic?.songID == "1440899824")
        #expect(song.appleMusic?.previewURL == "https://audio-ssl.itunes.apple.com/preview.m4a")
        #expect(song.appleMusic?.albumID == "name:周杰伦:叶惠美")
        #expect(song.appleMusic?.artists?.first?.name == "周杰伦")

        let ownedPlaylistRaw: [String: Any] = [
            "id": "p.user1",
            "type": "library-playlists",
            "attributes": ["name": "我的夜跑", "canEdit": true],
        ]
        let owned = try #require(AppleMusicAPI.parsePlaylist(ownedPlaylistRaw, storefront: "cn", isLibrary: true))
        #expect(owned.isOwned == true)
        #expect(owned.isSubscribed == false)
        #expect(owned.appleMusic?.isLibrary == true)

        let subscribedRaw: [String: Any] = [
            "id": "p.sub1",
            "type": "library-playlists",
            "attributes": ["name": "编辑推荐", "canEdit": false, "playParams": ["globalId": "pl.u-999"]],
        ]
        let subscribed = try #require(AppleMusicAPI.parsePlaylist(subscribedRaw, storefront: "cn", isLibrary: true))
        #expect(subscribed.isOwned == false)
        #expect(subscribed.isSubscribed == true)
        #expect(subscribed.appleMusic?.catalogID == "pl.u-999")

        #expect(AppleMusicAPI.releaseDateMS(from: "2003-07-31") == 1_059_609_600_000)
    }

    // MARK: - End-to-end Mocked AMP Requests

    @MainActor @Test func userPlaylistsIncludesLibrarySongsAndHandlesEmpty404() async throws {
        let (api, cleanup) = try Self.makeClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/v1/me/library/playlists") {
                return (404, Self.jsonData(["errors": [["status": "404", "title": "Resource Not Found"]]]))
            }
            if path.hasSuffix("/v1/me/library/songs") {
                return (404, Self.jsonData(["errors": [["status": "404", "title": "Resource Not Found"]]]))
            }
            return (404, Data())
        }
        defer { cleanup() }

        let playlists = try await api.userPlaylists()
        #expect(playlists.count == 1)
        #expect(playlists[0].name == "资料库歌曲")
        #expect(playlists[0].appleMusic?.isLibrarySongs == true)
        #expect(playlists[0].trackCount == 0)

        let songs = try await api.librarySongs()
        #expect(songs.isEmpty)
    }

    @MainActor @Test func libraryPlaylistDetailFallsBackToCatalogWhenLibraryTracks404() async throws {
        let (api, cleanup) = try Self.makeClient { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/v1/me/library/playlists/p.sub123") {
                return (200, Self.jsonData([
                    "data": [[
                        "id": "p.sub123",
                        "type": "library-playlists",
                        "attributes": ["name": "华语精选", "canEdit": false, "playParams": ["globalId": "pl.cat999"]],
                    ]],
                ]))
            }
            if path.hasSuffix("/v1/me/library/playlists/p.sub123/tracks") {
                return (404, Self.jsonData(["errors": [["status": "404"]]]))
            }
            if path.hasSuffix("/v1/catalog/cn/playlists/pl.cat999/tracks") {
                return (200, Self.jsonData([
                    "data": [[
                        "id": "12345678",
                        "type": "songs",
                        "attributes": [
                            "name": "七里香",
                            "artistName": "周杰伦",
                            "albumName": "七里香",
                            "durationInMillis": 299_000,
                            "previews": [["url": "https://audio-ssl.itunes.apple.com/qlx.m4a"]],
                        ],
                    ]],
                ]))
            }
            return (404, Data())
        }
        defer { cleanup() }

        let ref = AppleMusicPlaylistReference(
            playlistID: "p.sub123",
            isLibrary: true,
            catalogID: nil,
            isLibrarySongs: false,
            isChart: false,
            storefront: "cn"
        )
        let detail = try await api.playlistDetail(ref)
        #expect(detail.playlist?.name == "华语精选")
        #expect(detail.songs.count == 1)
        #expect(detail.songs[0].name == "七里香")
        #expect(detail.songs[0].appleMusic?.previewURL == "https://audio-ssl.itunes.apple.com/qlx.m4a")
    }

    @MainActor @Test func searchClampsLimitTo25AndFetchesSyllableLyrics() async throws {
        let recorder = AppleMusicRequestRecorder()
        let ttml = #"<tt><body><div><p begin="00:01.000" end="00:03.000"><span begin="00:01.000" end="00:02.000">稻</span><span begin="00:02.000" end="00:03.000">香</span></p></div></body></tt>"#

        let (api, cleanup) = try Self.makeClient { request in
            recorder.record(request)
            let path = request.url?.path ?? ""
            if path.hasSuffix("/v1/catalog/cn/search") {
                return (200, Self.jsonData([
                    "results": [
                        "songs": [
                            "data": [[
                                "id": "555001",
                                "type": "songs",
                                "attributes": [
                                    "name": "稻香",
                                    "artistName": "周杰伦",
                                    "albumName": "魔杰座",
                                    "durationInMillis": 223_000,
                                    "previews": [["url": "https://audio-ssl.itunes.apple.com/dx.m4a"]],
                                ],
                            ]],
                            "next": "/v1/catalog/cn/search?offset=25",
                        ],
                    ],
                ]))
            }
            if path.hasSuffix("/v1/catalog/cn/songs/555001/syllable-lyrics") {
                return (200, Self.jsonData([
                    "data": [[
                        "id": "555001",
                        "type": "syllable-lyrics",
                        "attributes": ["ttml": ttml],
                    ]],
                ]))
            }
            if path.hasSuffix("/v1/me/library") && request.httpMethod == "POST" {
                return (202, Data())
            }
            return (404, Data())
        }
        defer { cleanup() }

        let page = try await api.search(keyword: "稻香", type: .songs, limit: 50, offset: 0)
        #expect(page.songs.count == 1)
        #expect(page.hasMore)
        #expect(recorder.urls.contains { $0.contains("limit=25") })

        let lyric = try await api.lyric(for: page.songs[0])
        #expect(lyric.yrc?.lyric?.contains("(1000,1000,0)稻(2000,1000,0)香") == true)
        #expect(lyric.lrc?.lyric?.contains("[00:01.00]稻香") == true)

        try await api.addToLibrary(resourceType: "songs", catalogID: "555001")
        let post = try #require(recorder.lastPost)
        #expect(post.musicUserToken?.isEmpty == false)
        #expect(post.mediaUserToken?.isEmpty == false)
        #expect(post.contentLength == "0")
    }

    @Test func lyricsSourceExposesAppleMusicProvider() {
        #expect(LyricsSource.providers.contains(.appleMusic))
        #expect(LyricsSource.appleMusic.title == "Apple Music")
    }
}

private final class AppleMusicRequestRecorder: @unchecked Sendable {
    struct PostSnapshot: Sendable {
        let url: String
        let mediaUserToken: String?
        let musicUserToken: String?
        let contentLength: String?
    }

    private let lock = NSLock()
    private var recordedURLs: [String] = []
    private var recordedPost: PostSnapshot?

    var urls: [String] { lock.withLock { recordedURLs } }
    var lastPost: PostSnapshot? { lock.withLock { recordedPost } }

    func record(_ request: URLRequest) {
        lock.withLock {
            let url = request.url?.absoluteString ?? ""
            recordedURLs.append(url)
            if request.httpMethod == "POST" {
                recordedPost = PostSnapshot(
                    url: url,
                    mediaUserToken: request.value(forHTTPHeaderField: "Media-User-Token"),
                    musicUserToken: request.value(forHTTPHeaderField: "Music-User-Token"),
                    contentLength: request.value(forHTTPHeaderField: "Content-Length")
                )
            }
        }
    }
}

private final class AppleMusicAPIMockURLProtocol: URLProtocol, @unchecked Sendable {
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
              let id = request.value(forHTTPHeaderField: "X-AM-API-Test"),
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
