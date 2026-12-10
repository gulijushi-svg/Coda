// Apple Music catalog, cloud library, search, charts, and TTML syllable-lyrics API,
// adapted from N20xDuli/AM-Light (MIT, f1defb4); see ThirdPartyNotices/AM-Light.md.
import Foundation

struct AppleMusicTrackReference: Hashable, Codable, Sendable {
    /// Preferred stable track identifier (catalog numeric ID when known, otherwise library ID).
    let songID: String
    let catalogID: String?
    let libraryID: String?
    let albumID: String?
    let artists: [ProviderArtist]?
    let previewURL: String?
    let storefront: String?
    let audioTraits: [String]?
}

struct AppleMusicPlaylistReference: Hashable, Codable, Sendable {
    let playlistID: String
    let isLibrary: Bool
    let catalogID: String?
    var isLibrarySongs: Bool = false
    var isChart: Bool = false
    let storefront: String?
}

/// Full Apple Music `amp-api.music.apple.com` client built on `AppleMusicAuth`.
/// Provides home recommendations, storefront charts, cloud library (playlists, songs,
/// albums, artists, recent plays), catalog search & suggestions, detail pages,
/// cloud library writes, preview audio URLs, and official TTML syllable-synced lyrics.
@MainActor
final class AppleMusicAPI {
    static let shared = AppleMusicAPI()

    nonisolated static let librarySongsPlaylistID = "am:library-songs"
    nonisolated static let topSongsChartID = "am:chart-top-songs"
    nonisolated static let defaultLocale = "zh-Hans-CN"

    struct HomeFeed {
        let playlists: [ProviderPlaylist]
        let trendingSongs: [ProviderSong]
        let albums: [ProviderAlbum]
    }

    struct ChartEntry {
        let playlist: ProviderPlaylist
        let preview: [ProviderSong]
    }

    struct SearchPage {
        let songs: [ProviderSong]
        let artists: [ProviderArtist]
        let albums: [ProviderAlbum]
        let playlists: [ProviderPlaylist]
        let hasMore: Bool
    }

    private let auth: AppleMusicAuth

    init(auth: AppleMusicAuth? = nil) {
        self.auth = auth ?? .shared
    }

    var storefront: String { auth.storefront }
    var isLoggedIn: Bool { auth.isLoggedIn }

    // MARK: - Home & Discovery

    /// Fetches personalized Apple Music recommendations (`v1/me/recommendations`, when signed in)
    /// concurrently with storefront charts (`v1/catalog/{sf}/charts?types=songs,playlists,albums`).
    func homeFeed() async throws -> HomeFeed {
        let sf = storefront
        let loc = Self.defaultLocale
        let signedIn = isLoggedIn

        async let recTask = fetchHomeRecommendations(signedIn: signedIn, storefront: sf, locale: loc)
        async let chartsTask = fetchHomeCharts(storefront: sf, locale: loc)

        let (rec, charts) = await (recTask, chartsTask)
        guard rec != nil || charts != nil else {
            throw AppleMusicError.network("无法加载 Apple Music 推荐与榜单")
        }

        var playlists: [ProviderPlaylist] = []
        var seenPlaylistIDs = Set<String>()
        var albums: [ProviderAlbum] = []
        var seenAlbumIDs = Set<String>()

        if let rec {
            for item in rec.playlists {
                let key = item.appleMusic?.playlistID ?? String(item.id)
                if seenPlaylistIDs.insert(key).inserted { playlists.append(item) }
            }
            for item in rec.albums {
                if seenAlbumIDs.insert(item.id).inserted { albums.append(item) }
            }
        }

        var trendingSongs: [ProviderSong] = []
        if let charts {
            trendingSongs = charts.songs
            for item in charts.playlists {
                let key = item.appleMusic?.playlistID ?? String(item.id)
                if seenPlaylistIDs.insert(key).inserted { playlists.append(item) }
            }
            for item in charts.albums {
                if seenAlbumIDs.insert(item.id).inserted { albums.append(item) }
            }
        }

        return HomeFeed(playlists: playlists, trendingSongs: trendingSongs, albums: albums)
    }

    func recommendedPlaylists(limit: Int = 30) async throws -> [ProviderPlaylist] {
        let feed = try await homeFeed()
        return Array(feed.playlists.prefix(max(1, limit)))
    }

    /// Personalized daily picks: prefers tracks from the user's first personal mix playlist
    /// in `v1/me/recommendations`, falling back to recent plays or storefront top songs.
    func dailySongs(limit: Int = 30) async throws -> [ProviderSong] {
        let sf = storefront
        let loc = Self.defaultLocale

        if isLoggedIn,
           let rec = try? await fetchJSON(path: "v1/me/recommendations?l=\(loc)&limit=10", storefrontHint: sf) {
            let parsed = Self.parseRecommendations(rec, storefront: sf)
            for candidate in parsed.playlists.prefix(3) {
                if let ref = candidate.appleMusic,
                   let detail = try? await playlistDetail(ref),
                   !detail.songs.isEmpty {
                    return Array(detail.songs.prefix(limit))
                }
            }
        }

        if let charts = try? await fetchJSON(
            path: "v1/catalog/\(sf)/charts?types=songs&extend=audioTraits&limit=\(min(max(limit, 1), 50))&l=\(loc)",
            storefrontHint: sf
        ) {
            let songs = Self.parseChartsResponse(charts, storefront: sf).songs
            if !songs.isEmpty { return Array(songs.prefix(limit)) }
        }

        if isLoggedIn {
            let recent = try await recentPlays(limit: limit)
            if !recent.isEmpty { return recent }
        }

        return []
    }

    func charts() async throws -> [ChartEntry] {
        let sf = storefront
        let loc = Self.defaultLocale
        let json = try await fetchJSON(
            path: "v1/catalog/\(sf)/charts?types=songs,playlists&extend=audioTraits&limit=30&l=\(loc)",
            storefrontHint: sf
        )
        let parsed = Self.parseChartsResponse(json, storefront: sf)
        var entries: [ChartEntry] = []

        if !parsed.songs.isEmpty {
            var topChart = ProviderPlaylist(
                id: Self.stablePositiveID(Self.topSongsChartID),
                name: "Apple Music 热门歌曲榜",
                coverURL: parsed.songs.first?.coverURL,
                trackCount: parsed.songs.count,
                source: .appleMusic
            )
            topChart.appleMusic = AppleMusicPlaylistReference(
                playlistID: Self.topSongsChartID,
                isLibrary: false,
                catalogID: nil,
                isLibrarySongs: false,
                isChart: true,
                storefront: sf
            )
            entries.append(ChartEntry(playlist: topChart, preview: Array(parsed.songs.prefix(10))))
        }

        for item in parsed.playlists {
            var chartPlaylist = item
            if let ref = item.appleMusic {
                chartPlaylist.appleMusic = AppleMusicPlaylistReference(
                    playlistID: ref.playlistID,
                    isLibrary: false,
                    catalogID: ref.catalogID ?? ref.playlistID,
                    isLibrarySongs: false,
                    isChart: true,
                    storefront: sf
                )
            }
            entries.append(ChartEntry(playlist: chartPlaylist, preview: []))
        }
        return entries
    }

    func newAlbums(limit: Int = 30, offset: Int = 0) async throws -> [ProviderAlbum] {
        let sf = storefront
        let loc = Self.defaultLocale
        let clampedLimit = min(max(limit, 1), 50)
        let json = try await fetchJSON(
            path: "v1/catalog/\(sf)/charts?types=albums&limit=\(clampedLimit)&offset=\(max(0, offset))&l=\(loc)",
            storefrontHint: sf
        )
        return Self.parseChartsResponse(json, storefront: sf).albums
    }

    // MARK: - Cloud Library

    func userPlaylists() async throws -> [ProviderPlaylist] {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = storefront
        let loc = Self.defaultLocale
        let ownerID = auth.userID

        async let parsedPlaylistsTask = fetchLibraryPlaylists(storefront: sf, locale: loc, ownerID: ownerID)
        async let libraryHeadTask = fetchLibrarySongsHead(storefront: sf, locale: loc)

        let parsedPlaylists = try await parsedPlaylistsTask
        let libraryHead = await libraryHeadTask

        var result: [ProviderPlaylist] = []
        var librarySongs = ProviderPlaylist(
            id: Self.stablePositiveID(Self.librarySongsPlaylistID),
            name: "资料库歌曲",
            coverURL: libraryHead.coverURL,
            trackCount: libraryHead.total,
            source: .appleMusic
        )
        librarySongs.appleMusic = AppleMusicPlaylistReference(
            playlistID: Self.librarySongsPlaylistID,
            isLibrary: true,
            catalogID: nil,
            isLibrarySongs: true,
            isChart: false,
            storefront: sf
        )
        librarySongs.ownerID = ownerID
        librarySongs.isOwned = true
        librarySongs.isSubscribed = false
        result.append(librarySongs)
        result.append(contentsOf: parsedPlaylists)
        return result
    }

    private func fetchHomeRecommendations(signedIn: Bool, storefront sf: String, locale loc: String) async -> (playlists: [ProviderPlaylist], albums: [ProviderAlbum])? {
        guard signedIn,
              let json = try? await fetchJSON(path: "v1/me/recommendations?l=\(loc)&limit=20", storefrontHint: sf) else {
            return nil
        }
        return Self.parseRecommendations(json, storefront: sf)
    }

    private func fetchHomeCharts(storefront sf: String, locale loc: String) async -> (songs: [ProviderSong], playlists: [ProviderPlaylist], albums: [ProviderAlbum])? {
        guard let json = try? await fetchJSON(
            path: "v1/catalog/\(sf)/charts?types=songs,playlists,albums&extend=audioTraits&limit=30&l=\(loc)",
            storefrontHint: sf
        ) else {
            return nil
        }
        return Self.parseChartsResponse(json, storefront: sf)
    }

    private func fetchLibraryPlaylists(storefront sf: String, locale loc: String, ownerID: String) async throws -> [ProviderPlaylist] {
        let items = try await fetchPaginatedData(
            initialPath: "v1/me/library/playlists?include=catalog&limit=100&l=\(loc)",
            maxPages: 10,
            allowEmptyNotFound: true
        )
        return items.compactMap { raw -> ProviderPlaylist? in
            guard var parsed = Self.parsePlaylist(raw, storefront: sf, isLibrary: true) else { return nil }
            parsed.ownerID = ownerID
            return parsed
        }
    }

    private func fetchLibrarySongsHead(storefront sf: String, locale loc: String) async -> (total: Int, coverURL: URL?) {
        let songsHead = try? await fetchJSONAllowingNotFound(
            path: "v1/me/library/songs?include=catalog&limit=1&l=\(loc)",
            storefrontHint: sf
        )
        let songsTotal = ((songsHead?["meta"] as? [String: Any])?["total"] as? Int)
            ?? ((songsHead?["data"] as? [[String: Any]])?.count ?? 0)
        let firstSongCover = ((songsHead?["data"] as? [[String: Any]])?.first)
            .flatMap { Self.parseSong($0, storefront: sf)?.coverURL }
        return (songsTotal, firstSongCover)
    }

    func librarySongs(maxPages: Int = 5) async throws -> [ProviderSong] {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = storefront
        let loc = Self.defaultLocale
        let rawItems = try await fetchPaginatedData(
            initialPath: "v1/me/library/songs?include=catalog&extend=audioTraits&limit=100&l=\(loc)",
            maxPages: maxPages,
            allowEmptyNotFound: true
        )
        return rawItems.compactMap { Self.parseSong($0, storefront: sf) }
    }

    func libraryAlbums(maxPages: Int = 5) async throws -> [ProviderAlbum] {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = storefront
        let loc = Self.defaultLocale
        let rawItems = try await fetchPaginatedData(
            initialPath: "v1/me/library/albums?include=catalog&limit=100&l=\(loc)",
            maxPages: maxPages,
            allowEmptyNotFound: true
        )
        return rawItems.compactMap { Self.parseAlbum($0, storefront: sf) }
    }

    func libraryArtists(maxPages: Int = 5) async throws -> [ProviderArtist] {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = storefront
        let loc = Self.defaultLocale
        let rawItems = try await fetchPaginatedData(
            initialPath: "v1/me/library/artists?include=catalog&limit=100&l=\(loc)",
            maxPages: maxPages,
            allowEmptyNotFound: true
        )
        return rawItems.compactMap { Self.parseArtist($0, storefront: sf) }
    }

    func recentPlays(limit: Int = 30) async throws -> [ProviderSong] {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = storefront
        let loc = Self.defaultLocale
        // Apple Music /v1/me/recent/played/tracks caps limit at 30.
        let clamped = min(max(limit, 1), 30)
        guard let json = try await fetchJSONAllowingNotFound(
            path: "v1/me/recent/played/tracks?limit=\(clamped)&extend=audioTraits&l=\(loc)",
            storefrontHint: sf
        ) else {
            return []
        }
        let items = json["data"] as? [[String: Any]] ?? []
        return items.compactMap { Self.parseSong($0, storefront: sf) }
    }

    // MARK: - Detail Endpoints

    /// Fetches playlist metadata and paginated tracks.
    /// Ports AM-Light's `fetch_library_container_tracks` strategy: library playlists fall back
    /// to catalog tracks when the library endpoint returns 404/empty or truncates subscribed lists at 100.
    func playlistDetail(_ reference: AppleMusicPlaylistReference) async throws -> (playlist: ProviderPlaylist?, songs: [ProviderSong]) {
        let sf = reference.storefront ?? storefront
        let loc = Self.defaultLocale

        if reference.isLibrarySongs || reference.playlistID == Self.librarySongsPlaylistID {
            let songs = try await librarySongs(maxPages: 5)
            return (nil, songs)
        }

        if reference.playlistID == Self.topSongsChartID {
            let json = try await fetchJSON(
                path: "v1/catalog/\(sf)/charts?types=songs&extend=audioTraits&limit=100&l=\(loc)",
                storefrontHint: sf
            )
            let songs = Self.parseChartsResponse(json, storefront: sf).songs
            return (nil, songs)
        }

        if reference.isLibrary {
            let encodedID = Self.encodePathSegment(reference.playlistID)
            var metadata: ProviderPlaylist?
            var catalogHint = reference.catalogID

            if let detailJSON = try? await fetchJSON(
                path: "v1/me/library/playlists/\(encodedID)?include=catalog&l=\(loc)",
                storefrontHint: sf
            ), let first = (detailJSON["data"] as? [[String: Any]])?.first {
                metadata = Self.parsePlaylist(first, storefront: sf, isLibrary: true)
                if catalogHint == nil {
                    catalogHint = metadata?.appleMusic?.catalogID
                }
            }

            let libraryTracksPath = "v1/me/library/playlists/\(encodedID)/tracks?include=catalog&extend=audioTraits&limit=100&l=\(loc)"
            var rawTracks: [[String: Any]] = []
            do {
                rawTracks = try await fetchPaginatedData(initialPath: libraryTracksPath, maxPages: 10, allowEmptyNotFound: true)
            } catch {
                if let cid = catalogHint, !cid.isEmpty {
                    let catPath = "v1/catalog/\(sf)/playlists/\(Self.encodePathSegment(cid))/tracks?extend=audioTraits&limit=100&l=\(loc)"
                    rawTracks = try await fetchPaginatedData(initialPath: catPath, maxPages: 10, allowEmptyNotFound: true)
                } else {
                    throw error
                }
            }

            if (rawTracks.isEmpty || rawTracks.count == 100), let cid = catalogHint, !cid.isEmpty {
                let catPath = "v1/catalog/\(sf)/playlists/\(Self.encodePathSegment(cid))/tracks?extend=audioTraits&limit=100&l=\(loc)"
                if let catTracks = try? await fetchPaginatedData(initialPath: catPath, maxPages: 10, allowEmptyNotFound: true),
                   catTracks.count > rawTracks.count {
                    rawTracks = catTracks
                }
            }

            let songs = rawTracks.compactMap { Self.parseSong($0, storefront: sf) }
            return (metadata, songs)
        }

        // Catalog playlist
        let pid = reference.catalogID ?? reference.playlistID
        let encodedID = Self.encodePathSegment(pid)
        let json = try await fetchJSON(
            path: "v1/catalog/\(sf)/playlists/\(encodedID)?include=tracks&extend=audioTraits&l=\(loc)",
            storefrontHint: sf
        )
        guard let first = (json["data"] as? [[String: Any]])?.first else {
            return (nil, [])
        }
        let metadata = Self.parsePlaylist(first, storefront: sf, isLibrary: false, isChart: reference.isChart)
        let tracksRel = (first["relationships"] as? [String: Any])?["tracks"] as? [String: Any]
        var rawTracks = tracksRel?["data"] as? [[String: Any]] ?? []
        if let nextHref = tracksRel?["next"] as? String, !nextHref.isEmpty {
            let baseTracksPath = "v1/catalog/\(sf)/playlists/\(encodedID)/tracks?extend=audioTraits&limit=100&l=\(loc)"
            let nextPath = Self.buildNextAMPPath(initialPath: baseTracksPath, nextHref: nextHref)
            if let more = try? await fetchPaginatedData(initialPath: nextPath, maxPages: 9, allowEmptyNotFound: true) {
                rawTracks.append(contentsOf: more)
            }
        }
        let songs = rawTracks.compactMap { Self.parseSong($0, storefront: sf) }
        return (metadata, songs)
    }

    func albumDetail(id: String, name: String = "", artistName: String = "") async throws -> (album: ProviderAlbum?, artist: ProviderArtist?, description: String, songs: [ProviderSong]) {
        let sf = storefront
        let loc = Self.defaultLocale
        let resolvedID: String
        if id.hasPrefix("l.") || Self.isCatalogNumericID(id) {
            resolvedID = id
        } else if let found = try await resolveCatalogAlbumID(name: name, artistName: artistName) {
            resolvedID = found
        } else {
            return (nil, nil, "", [])
        }

        let encoded = Self.encodePathSegment(resolvedID)
        let isLibrary = resolvedID.hasPrefix("l.")

        let path = isLibrary
            ? "v1/me/library/albums/\(encoded)?include=tracks,catalog&extend=audioTraits&l=\(loc)"
            : "v1/catalog/\(sf)/albums/\(encoded)?include=tracks,artists&extend=audioTraits&l=\(loc)"
        let json = try await fetchJSON(path: path, storefrontHint: sf)
        guard let first = (json["data"] as? [[String: Any]])?.first else {
            return (nil, nil, "", [])
        }

        let attrs = first["attributes"] as? [String: Any] ?? [:]
        let notes = attrs["editorialNotes"] as? [String: Any]
        let description = (notes?["standard"] as? String) ?? (notes?["short"] as? String) ?? ""
        let album = Self.parseAlbum(first, storefront: sf)

        let rels = first["relationships"] as? [String: Any]
        let artistRaw = ((rels?["artists"] as? [String: Any])?["data"] as? [[String: Any]])?.first
            ?? (((((rels?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first?["relationships"] as? [String: Any])?["artists"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let artist = artistRaw.flatMap { Self.parseArtist($0, storefront: sf) }

        let tracksRel = rels?["tracks"] as? [String: Any]
        var rawTracks = tracksRel?["data"] as? [[String: Any]] ?? []
        if let nextHref = tracksRel?["next"] as? String, !nextHref.isEmpty {
            let basePath = isLibrary
                ? "v1/me/library/albums/\(encoded)/tracks?include=catalog&extend=audioTraits&limit=100&l=\(loc)"
                : "v1/catalog/\(sf)/albums/\(encoded)/tracks?extend=audioTraits&limit=100&l=\(loc)"
            let nextPath = Self.buildNextAMPPath(initialPath: basePath, nextHref: nextHref)
            if let more = try? await fetchPaginatedData(initialPath: nextPath, maxPages: 5, allowEmptyNotFound: true) {
                rawTracks.append(contentsOf: more)
            }
        }
        let songs = rawTracks.compactMap { Self.parseSong($0, storefront: sf) }
        return (album, artist, description, songs)
    }

    func artistDetail(id: String, name: String) async throws -> (artist: ProviderArtist?, description: String, songs: [ProviderSong]) {
        let sf = storefront
        let loc = Self.defaultLocale
        let catalogID = try await resolveCatalogArtistID(id: id, name: name, storefront: sf)
        guard let catalogID else { return (nil, "", []) }

        let encoded = Self.encodePathSegment(catalogID)
        let path = "v1/catalog/\(sf)/artists/\(encoded)?views=top-songs&limit%5Bartists:top-songs%5D=30&extend=editorialArtwork,audioTraits&l=\(loc)"
        let json = try await fetchJSON(path: path, storefrontHint: sf)
        guard let first = (json["data"] as? [[String: Any]])?.first else {
            return (nil, "", [])
        }
        let artist = Self.parseArtist(first, storefront: sf)
        let attrs = first["attributes"] as? [String: Any] ?? [:]
        let notes = attrs["editorialNotes"] as? [String: Any]
        let description = (notes?["standard"] as? String) ?? (notes?["short"] as? String) ?? ""
        let topSongsRaw = (((first["views"] as? [String: Any])?["top-songs"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
        let songs = topSongsRaw.compactMap { Self.parseSong($0, storefront: sf) }
        return (artist, description, songs)
    }

    func artistAlbums(id: String, name: String, limit: Int = 30, offset: Int = 0) async throws -> (albums: [ProviderAlbum], hasMore: Bool) {
        let sf = storefront
        let loc = Self.defaultLocale
        guard let catalogID = try await resolveCatalogArtistID(id: id, name: name, storefront: sf) else {
            return ([], false)
        }
        let encoded = Self.encodePathSegment(catalogID)
        let clampedLimit = min(max(limit, 1), 100)
        let path = "v1/catalog/\(sf)/artists/\(encoded)/view/full-albums?limit=\(clampedLimit)&offset=\(max(0, offset))&l=\(loc)"
        let json = try await fetchJSON(path: path, storefrontHint: sf)
        let raw = json["data"] as? [[String: Any]] ?? []
        let albums = raw.compactMap { Self.parseAlbum($0, storefront: sf) }
        let hasMore = (json["next"] as? String)?.isEmpty == false

        // Fall back to singles when an artist has no full-length albums on the first page.
        if albums.isEmpty, offset == 0 {
            let singlesPath = "v1/catalog/\(sf)/artists/\(encoded)/view/singles?limit=\(clampedLimit)&l=\(loc)"
            if let sJSON = try? await fetchJSON(path: singlesPath, storefrontHint: sf) {
                let singlesRaw = sJSON["data"] as? [[String: Any]] ?? []
                let singles = singlesRaw.compactMap { Self.parseAlbum($0, storefront: sf) }
                return (singles, (sJSON["next"] as? String)?.isEmpty == false)
            }
        }
        return (albums, hasMore)
    }

    // MARK: - Search & Suggestions

    func search(keyword: String, type: NeteaseAPI.SearchType, limit: Int = 25, offset: Int = 0) async throws -> SearchPage {
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return SearchPage(songs: [], artists: [], albums: [], playlists: [], hasMore: false)
        }
        let sf = storefront
        let loc = Self.defaultLocale
        let typeParam: String
        switch type {
        case .songs: typeParam = "songs"
        case .artists: typeParam = "artists"
        case .albums: typeParam = "albums"
        case .playlists: typeParam = "playlists"
        }
        // Apple Music catalog search strictly caps limit at 25.
        let clampedLimit = min(max(limit, 1), 25)
        let encodedTerm = Self.encodeQueryValue(trimmed)
        let path = "v1/catalog/\(sf)/search?term=\(encodedTerm)&types=\(typeParam)&limit=\(clampedLimit)&offset=\(max(0, offset))&extend=audioTraits&l=\(loc)"
        let json = try await fetchJSON(path: path, storefrontHint: sf)
        return Self.parseSearchResponse(json, type: type, storefront: sf)
    }

    func searchSuggestions(keyword: String, limit: Int = 8) async throws -> [String] {
        let sf = storefront
        let loc = Self.defaultLocale
        let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            let json = try await fetchJSON(
                path: "v1/catalog/\(sf)/charts?types=songs&limit=\(min(max(limit, 1), 15))&l=\(loc)",
                storefrontHint: sf
            )
            let songs = Self.parseChartsResponse(json, storefront: sf).songs
            return Array(songs.map(\.name).prefix(limit))
        }
        let encoded = Self.encodeQueryValue(trimmed)
        let clamped = min(max(limit, 1), 10)
        let json = try await fetchJSON(
            path: "v1/catalog/\(sf)/search/suggestions?term=\(encoded)&kinds=terms&limit=\(clamped)&l=\(loc)",
            storefrontHint: sf
        )
        let suggestions = ((json["results"] as? [String: Any])?["suggestions"] as? [[String: Any]]) ?? []
        return suggestions.compactMap { item in
            (item["displayTerm"] as? String) ?? (item["searchTerm"] as? String)
        }
    }

    // MARK: - Playback Preview & Official TTML Syllable Lyrics

    /// Resolves Apple Music's official preview audio URL (`attributes.previews[0].url`).
    /// Coda's `PlaybackSourceResolver` prefers full-length streams from imported sources or
    /// other logged-in platforms first, and falls back to this preview instead of failing silently.
    func previewURL(for song: ProviderSong) async throws -> String? {
        if let cached = song.appleMusic?.previewURL, !cached.isEmpty {
            return cached
        }
        let sf = song.appleMusic?.storefront ?? storefront
        let catalogID = await resolveCatalogSongID(for: song, storefront: sf)
        guard let catalogID else { return nil }

        let json = try await fetchJSON(
            path: "v1/catalog/\(sf)/songs/\(Self.encodePathSegment(catalogID))?l=\(Self.defaultLocale)",
            storefrontHint: sf
        )
        guard let first = (json["data"] as? [[String: Any]])?.first,
              let parsed = Self.parseSong(first, storefront: sf) else {
            return nil
        }
        return parsed.appleMusic?.previewURL
    }

    /// Fetches official Apple Music TTML syllable-synced lyrics (`syllable-lyrics`, falling back
    /// to line-synced `lyrics`) and converts them into Coda's native `LyricResponse`.
    func lyric(for song: ProviderSong) async throws -> LyricResponse {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = song.appleMusic?.storefront ?? storefront
        guard let catalogID = await resolveCatalogSongID(for: song, storefront: sf) else {
            return LyricResponse(lrc: nil, tlyric: nil, romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                                 lyricUser: nil, transUser: nil, nolyric: true, uncollected: nil)
        }
        return try await lyric(catalogID: catalogID, storefront: sf)
    }

    func lyric(catalogID: String, storefront sfOverride: String? = nil) async throws -> LyricResponse {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = sfOverride ?? storefront
        let encoded = Self.encodePathSegment(catalogID)

        // Port of AM-Light lyrics.rs Tier 1A: try localized syllable-lyrics first, then bare, then line lyrics.
        let paths = [
            "v1/catalog/\(sf)/songs/\(encoded)/syllable-lyrics?l%5Blyrics%5D=zh-Hans-CN&l%5Bscript%5D=en-Latn&extend=ttmlLocalizations",
            "v1/catalog/\(sf)/songs/\(encoded)/syllable-lyrics",
            "v1/catalog/\(sf)/songs/\(encoded)/lyrics?l%5Blyrics%5D=zh-Hans-CN&extend=ttmlLocalizations",
            "v1/catalog/\(sf)/songs/\(encoded)/lyrics",
        ]

        var lineFallback: LyricResponse?
        for path in paths {
            guard let json = try? await fetchJSON(path: path, storefrontHint: sf) else { continue }
            let pair = AppleMusicTTMLParser.extractTTMLPair(from: json)
            if let parsed = AppleMusicTTMLParser.parseBest(localizedTTML: pair.localized, baseTTML: pair.base) {
                if parsed.yrc != nil {
                    return parsed
                }
                if lineFallback == nil {
                    lineFallback = parsed
                }
            }
        }

        if let lineFallback { return lineFallback }
        return LyricResponse(lrc: nil, tlyric: nil, romalrc: nil, yrc: nil, ytlrc: nil, yromalrc: nil,
                             lyricUser: nil, transUser: nil, nolyric: true, uncollected: nil)
    }

    // MARK: - Cloud Library Writes

    func addToLibrary(resourceType: String, catalogID: String) async throws {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let clean = catalogID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { throw AppleMusicError.invalidResponse }
        let path = "v1/me/library?ids%5B\(resourceType)%5D=\(Self.encodeQueryValue(clean))"
        let (status, data) = try await auth.sendAMPRequest(path: path, method: "POST", body: nil, storefrontHint: storefront)
        guard (200..<300).contains(status) else {
            if status == 401 || status == 403 { throw AppleMusicError.authRequired }
            throw AppleMusicError.network(AppleMusicAuth.formatAppleAPIError(status: status, body: String(decoding: data, as: UTF8.self)))
        }
    }

    func createLibraryPlaylist(name: String, description: String = "") async throws -> ProviderPlaylist {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AppleMusicError.invalidResponse }
        var attrs: [String: Any] = ["name": trimmed]
        if !description.isEmpty { attrs["description"] = description }
        let payload: [String: Any] = ["attributes": attrs]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let (status, data) = try await auth.sendAMPRequest(path: "v1/me/library/playlists", method: "POST", body: body, storefrontHint: storefront)
        guard (200..<300).contains(status) else {
            if status == 401 || status == 403 { throw AppleMusicError.authRequired }
            throw AppleMusicError.network(AppleMusicAuth.formatAppleAPIError(status: status, body: String(decoding: data, as: UTF8.self)))
        }
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let first = (json["data"] as? [[String: Any]])?.first,
           var parsed = Self.parsePlaylist(first, storefront: storefront, isLibrary: true) {
            parsed.ownerID = auth.userID
            parsed.isOwned = true
            return parsed
        }
        throw AppleMusicError.invalidResponse
    }

    func addTracksToLibraryPlaylist(playlistID: String, songs: [ProviderSong]) async throws {
        guard isLoggedIn else { throw AppleMusicError.authRequired }
        let sf = storefront
        var entries: [[String: String]] = []
        for song in songs {
            if let cid = await resolveCatalogSongID(for: song, storefront: sf) {
                entries.append(["id": cid, "type": "songs"])
            } else if let lid = song.appleMusic?.libraryID, !lid.isEmpty {
                entries.append(["id": lid, "type": "library-songs"])
            }
        }
        guard !entries.isEmpty else { throw MusicProviderError.missingTrack }

        // Batch up to 50 tracks per request, matching AM-Light's safe batch limit.
        let encodedPID = Self.encodePathSegment(playlistID)
        let path = "v1/me/library/playlists/\(encodedPID)/tracks"
        for start in stride(from: 0, to: entries.count, by: 50) {
            let chunk = Array(entries[start..<min(start + 50, entries.count)])
            let body = try JSONSerialization.data(withJSONObject: ["data": chunk])
            let (status, data) = try await auth.sendAMPRequest(path: path, method: "POST", body: body, storefrontHint: sf)
            guard (200..<300).contains(status) else {
                if status == 401 || status == 403 { throw AppleMusicError.authRequired }
                throw AppleMusicError.network(AppleMusicAuth.formatAppleAPIError(status: status, body: String(decoding: data, as: UTF8.self)))
            }
        }
    }

    // MARK: - Internal ID resolution & pagination

    func resolveCatalogSongID(for song: ProviderSong, storefront sf: String) async -> String? {
        if let cid = song.appleMusic?.catalogID, !cid.isEmpty {
            return cid
        }
        if let sid = song.appleMusic?.songID, Self.isCatalogNumericID(sid) {
            return sid
        }
        if let lid = song.appleMusic?.libraryID, !lid.isEmpty, isLoggedIn {
            if let json = try? await fetchJSON(
                path: "v1/me/library/songs/\(Self.encodePathSegment(lid))/catalog?l=\(Self.defaultLocale)",
                storefrontHint: sf
            ), let cid = ((json["data"] as? [[String: Any]])?.first?["id"] as? String), !cid.isEmpty {
                return cid
            }
        }
        let query = [song.name, song.artists].filter { !$0.isEmpty }.joined(separator: " ")
        guard !query.isEmpty,
              let page = try? await search(keyword: query, type: .songs, limit: 5, offset: 0) else {
            return nil
        }
        let titleKey = song.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = page.songs.first(where: { $0.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == titleKey }) {
            return exact.appleMusic?.catalogID
        }
        return page.songs.first?.appleMusic?.catalogID
    }

    private func resolveCatalogArtistID(id: String, name: String, storefront sf: String) async throws -> String? {
        if Self.isCatalogNumericID(id) { return id }
        if id.hasPrefix("r."), isLoggedIn {
            if let json = try? await fetchJSON(
                path: "v1/me/library/artists/\(Self.encodePathSegment(id))?include=catalog&l=\(Self.defaultLocale)",
                storefrontHint: sf
            ), let first = (json["data"] as? [[String: Any]])?.first,
               let catID = (((first["relationships"] as? [String: Any])?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first?["id"] as? String,
               !catID.isEmpty {
                return catID
            }
        }
        guard !name.isEmpty else { return nil }
        let page = try await search(keyword: name, type: .artists, limit: 5, offset: 0)
        return page.artists.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame })?.id
            ?? page.artists.first?.id
    }

    private func resolveCatalogAlbumID(name: String, artistName: String) async throws -> String? {
        let query = [name, artistName].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !query.isEmpty else { return nil }
        let page = try await search(keyword: query, type: .albums, limit: 5, offset: 0)
        let titleKey = name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let exact = page.albums.first(where: { $0.name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) == titleKey }) {
            return exact.id
        }
        return page.albums.first?.id
    }

    private func fetchJSON(path: String, storefrontHint: String? = nil) async throws -> [String: Any] {
        guard let json = try await fetchJSONCore(path: path, storefrontHint: storefrontHint, allowNotFound: false) else {
            throw AppleMusicError.invalidResponse
        }
        return json
    }

    private func fetchJSONAllowingNotFound(path: String, storefrontHint: String? = nil) async throws -> [String: Any]? {
        try await fetchJSONCore(path: path, storefrontHint: storefrontHint, allowNotFound: true)
    }

    private func fetchJSONCore(path: String, storefrontHint: String?, allowNotFound: Bool) async throws -> [String: Any]? {
        var lastError: Error = AppleMusicError.invalidResponse
        for attempt in 0..<2 {
            try Task.checkCancellation()
            let (status, data) = try await auth.sendAMPRequest(path: path, method: "GET", body: nil, storefrontHint: storefrontHint ?? storefront)
            if (200..<300).contains(status) {
                guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    throw AppleMusicError.invalidResponse
                }
                return json
            }
            if status == 404, allowNotFound {
                return nil
            }
            if status == 401 || status == 403 {
                throw AppleMusicError.authRequired
            }
            let detail = AppleMusicAuth.formatAppleAPIError(status: status, body: String(decoding: data, as: UTF8.self))
            lastError = AppleMusicError.network(detail)
            if attempt == 0 && (status == 429 || (500...504).contains(status)) {
                try? await Task.sleep(for: .milliseconds(300))
                continue
            }
            throw lastError
        }
        throw lastError
    }

    private func fetchPaginatedData(initialPath: String, maxPages: Int, allowEmptyNotFound: Bool = false) async throws -> [[String: Any]] {
        var collected: [[String: Any]] = []
        var seenIDs = Set<String>()
        var currentPath = initialPath

        for pageIndex in 0..<max(1, maxPages) {
            try Task.checkCancellation()
            // Trailing pages (pageIndex > 0) returning 404 indicate clean EOF;
            // page 0 returning 404 on library endpoints indicates an empty library/playlist.
            let allowNotFound = allowEmptyNotFound || pageIndex > 0
            guard let json = try await fetchJSONCore(path: currentPath, storefrontHint: storefront, allowNotFound: allowNotFound) else {
                break
            }
            let batch = json["data"] as? [[String: Any]] ?? []
            var added = 0
            for item in batch {
                if let id = item["id"] as? String, !id.isEmpty {
                    if seenIDs.insert(id).inserted {
                        collected.append(item)
                        added += 1
                    }
                } else {
                    collected.append(item)
                    added += 1
                }
            }
            guard added > 0, let nextHref = json["next"] as? String, !nextHref.isEmpty else { break }
            let nextPath = Self.buildNextAMPPath(initialPath: initialPath, nextHref: nextHref)
            guard nextPath != currentPath else { break }
            currentPath = nextPath
        }
        return collected
    }

    // MARK: - Pure JSON & URL Helpers (unit-tested)

    nonisolated static func isCatalogNumericID(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && trimmed.allSatisfy { $0.isASCII && $0.isNumber }
    }

    nonisolated static func stablePositiveID(_ value: String) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return max(1, Int(hash & 0x7fff_ffff))
    }

    nonisolated static func encodePathSegment(_ value: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?&=#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    nonisolated static func encodeQueryValue(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    /// Merges missing query parameters from `initialPath` (such as `include=catalog`,
    /// `extend=audioTraits`, `l=zh-Hans-CN`) onto Apple Music's relative `next` cursor.
    /// Adapted from AM-Light `build_next_amp_path`.
    nonisolated static func buildNextAMPPath(initialPath: String, nextHref: String) -> String {
        let trimmedNext = nextHref.trimmingCharacters(in: .whitespacesAndNewlines)
        let relativeNext: String
        if trimmedNext.hasPrefix("https://amp-api.music.apple.com/") {
            relativeNext = String(trimmedNext.dropFirst("https://amp-api.music.apple.com/".count))
        } else {
            relativeNext = String(trimmedNext.drop(while: { $0 == "/" }))
        }

        guard let initComps = URLComponents(string: "https://amp-api.music.apple.com/\(initialPath.drop(while: { $0 == "/" }))"),
              var nextComps = URLComponents(string: "https://amp-api.music.apple.com/\(relativeNext)") else {
            return relativeNext
        }

        let existingNames = Set((nextComps.queryItems ?? []).map(\.name))
        var merged = nextComps.queryItems ?? []
        for item in initComps.queryItems ?? [] {
            if item.name == "offset" || item.name == "cursor" { continue }
            if !existingNames.contains(item.name) {
                merged.append(item)
            }
        }
        nextComps.queryItems = merged.isEmpty ? nil : merged
        let path = nextComps.percentEncodedPath.drop(while: { $0 == "/" })
        if let query = nextComps.percentEncodedQuery, !query.isEmpty {
            return "\(path)?\(query)"
        }
        return String(path)
    }

    nonisolated static func artworkURL(from attributes: [String: Any]?, size: Int = 600) -> URL? {
        guard let artwork = attributes?["artwork"] as? [String: Any],
              var raw = artwork["url"] as? String, !raw.isEmpty else {
            return nil
        }
        raw = raw
            .replacingOccurrences(of: "{w}", with: "\(size)")
            .replacingOccurrences(of: "{h}", with: "\(size)")
            .replacingOccurrences(of: "{f}", with: "jpg")
        return URL(string: raw)
    }

    nonisolated static func releaseDateMS(from raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let datePart = String(trimmed.prefix(10))
        let comps = datePart.split(separator: "-")
        guard comps.count == 3,
              let year = Int(comps[0]),
              let month = Int(comps[1]),
              let day = Int(comps[2]) else {
            return nil
        }
        var dc = DateComponents()
        dc.year = year
        dc.month = month
        dc.day = day
        dc.timeZone = TimeZone(secondsFromGMT: 0)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let date = cal.date(from: dc) else { return nil }
        return Int(date.timeIntervalSince1970 * 1000)
    }

    nonisolated static func parseSong(_ raw: [String: Any], storefront: String) -> ProviderSong? {
        guard let rawID = raw["id"] as? String, !rawID.isEmpty else { return nil }
        let type = (raw["type"] as? String ?? "").lowercased()
        let attrs = raw["attributes"] as? [String: Any] ?? [:]
        let rels = raw["relationships"] as? [String: Any]
        let catalogNode = ((rels?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let catalogAttrs = catalogNode?["attributes"] as? [String: Any]
        let catalogRels = catalogNode?["relationships"] as? [String: Any]

        let isLibrary = type == "library-songs" || rawID.hasPrefix("i.")
        let playParams = attrs["playParams"] as? [String: Any]
        let catalogID: String? = {
            if let id = catalogNode?["id"] as? String, !id.isEmpty { return id }
            if let cid = playParams?["catalogId"] as? String, !cid.isEmpty { return cid }
            if !isLibrary, isCatalogNumericID(rawID) { return rawID }
            return nil
        }()
        let libraryID = isLibrary ? rawID : nil
        let songID = catalogID ?? rawID

        let name = ((attrs["name"] as? String) ?? (catalogAttrs?["name"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let artistName = ((attrs["artistName"] as? String) ?? (catalogAttrs?["artistName"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let albumName = ((attrs["albumName"] as? String) ?? (catalogAttrs?["albumName"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let durationMS = (attrs["durationInMillis"] as? Int)
            ?? (catalogAttrs?["durationInMillis"] as? Int)
            ?? 0
        let cover = artworkURL(from: attrs) ?? artworkURL(from: catalogAttrs)

        let previews = (attrs["previews"] as? [[String: Any]]) ?? (catalogAttrs?["previews"] as? [[String: Any]])
        let previewURL = previews?.first?["url"] as? String

        let audioTraits = (attrs["audioTraits"] as? [String]) ?? (catalogAttrs?["audioTraits"] as? [String])

        let rawAlbumID = (((rels?["albums"] as? [String: Any])?["data"] as? [[String: Any]])?.first?["id"] as? String)
            ?? (((catalogRels?["albums"] as? [String: Any])?["data"] as? [[String: Any]])?.first?["id"] as? String)
        let albumID = rawAlbumID ?? (albumName.isEmpty ? nil : "name:\(artistName):\(albumName)")

        let artistNodes = ((rels?["artists"] as? [String: Any])?["data"] as? [[String: Any]])
            ?? ((catalogRels?["artists"] as? [String: Any])?["data"] as? [[String: Any]])
            ?? []
        var parsedArtists: [ProviderArtist] = artistNodes.compactMap { node in
            guard let aid = node["id"] as? String, !aid.isEmpty else { return nil }
            let aAttrs = node["attributes"] as? [String: Any]
            let aName = (aAttrs?["name"] as? String) ?? artistName
            guard !aName.isEmpty else { return nil }
            return ProviderArtist(id: aid, name: aName, coverURL: artworkURL(from: aAttrs, size: 300), source: .appleMusic)
        }
        if parsedArtists.isEmpty, !artistName.isEmpty {
            parsedArtists = [ProviderArtist(id: "name:\(artistName)", name: artistName, coverURL: nil, source: .appleMusic)]
        }

        let reference = AppleMusicTrackReference(
            songID: songID,
            catalogID: catalogID,
            libraryID: libraryID,
            albumID: albumID,
            artists: parsedArtists.isEmpty ? nil : parsedArtists,
            previewURL: previewURL,
            storefront: storefront,
            audioTraits: audioTraits
        )

        return ProviderSong(
            id: catalogID.flatMap(Int.init) ?? stablePositiveID(songID),
            name: name,
            artists: artistName,
            album: albumName,
            coverURL: cover,
            duration: Double(durationMS) / 1000.0,
            source: .appleMusic,
            appleMusic: reference,
            fee: 0
        )
    }

    nonisolated static func parsePlaylist(_ raw: [String: Any], storefront: String, isLibrary: Bool, isChart: Bool = false) -> ProviderPlaylist? {
        guard let rawID = raw["id"] as? String, !rawID.isEmpty else { return nil }
        let attrs = raw["attributes"] as? [String: Any] ?? [:]
        let rels = raw["relationships"] as? [String: Any]
        let catalogNode = ((rels?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let catalogAttrs = catalogNode?["attributes"] as? [String: Any]

        let name = ((attrs["name"] as? String) ?? (catalogAttrs?["name"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let playParams = attrs["playParams"] as? [String: Any]
        let catalogID: String? = {
            if let cid = catalogNode?["id"] as? String, !cid.isEmpty { return cid }
            if let gid = playParams?["globalId"] as? String, !gid.isEmpty { return gid }
            if !isLibrary { return rawID }
            return nil
        }()

        let cover = artworkURL(from: attrs) ?? artworkURL(from: catalogAttrs)
        let tracksRel = rels?["tracks"] as? [String: Any]
        let trackCount = ((tracksRel?["meta"] as? [String: Any])?["total"] as? Int)
            ?? ((tracksRel?["data"] as? [[String: Any]])?.count ?? 0)

        let canEdit = attrs["canEdit"] as? Bool
        let isOwned: Bool? = isLibrary ? (canEdit ?? true) : false
        let isSubscribed: Bool? = isLibrary ? !(canEdit ?? true) : nil

        let ref = AppleMusicPlaylistReference(
            playlistID: rawID,
            isLibrary: isLibrary,
            catalogID: catalogID,
            isLibrarySongs: false,
            isChart: isChart,
            storefront: storefront
        )

        var playlist = ProviderPlaylist(
            id: stablePositiveID(rawID),
            name: name,
            coverURL: cover,
            trackCount: trackCount,
            source: .appleMusic
        )
        playlist.appleMusic = ref
        playlist.isOwned = isOwned
        playlist.isSubscribed = isSubscribed
        return playlist
    }

    nonisolated static func parseAlbum(_ raw: [String: Any], storefront: String) -> ProviderAlbum? {
        guard let rawID = raw["id"] as? String, !rawID.isEmpty else { return nil }
        let attrs = raw["attributes"] as? [String: Any] ?? [:]
        let rels = raw["relationships"] as? [String: Any]
        let catalogNode = ((rels?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let catalogAttrs = catalogNode?["attributes"] as? [String: Any]

        let name = ((attrs["name"] as? String) ?? (catalogAttrs?["name"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let playParams = attrs["playParams"] as? [String: Any]
        let resolvedID = (catalogNode?["id"] as? String)
            ?? (playParams?["catalogId"] as? String)
            ?? rawID

        let artistName = (attrs["artistName"] as? String) ?? (catalogAttrs?["artistName"] as? String) ?? ""
        let cover = artworkURL(from: attrs) ?? artworkURL(from: catalogAttrs)
        let trackCount = (attrs["trackCount"] as? Int) ?? (catalogAttrs?["trackCount"] as? Int)
        let isSingle = (attrs["isSingle"] as? Bool) ?? (catalogAttrs?["isSingle"] as? Bool) ?? false
        let releaseDate = (attrs["releaseDate"] as? String) ?? (catalogAttrs?["releaseDate"] as? String)

        return ProviderAlbum(
            id: resolvedID,
            name: name,
            artistName: artistName,
            coverURL: cover,
            source: .appleMusic,
            trackCount: trackCount,
            releaseType: isSingle ? "Single" : nil,
            releaseDateMS: releaseDateMS(from: releaseDate)
        )
    }

    nonisolated static func parseArtist(_ raw: [String: Any], storefront: String) -> ProviderArtist? {
        guard let rawID = raw["id"] as? String, !rawID.isEmpty else { return nil }
        let attrs = raw["attributes"] as? [String: Any] ?? [:]
        let rels = raw["relationships"] as? [String: Any]
        let catalogNode = ((rels?["catalog"] as? [String: Any])?["data"] as? [[String: Any]])?.first
        let catalogAttrs = catalogNode?["attributes"] as? [String: Any]

        let name = ((attrs["name"] as? String) ?? (catalogAttrs?["name"] as? String) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }

        let resolvedID = (catalogNode?["id"] as? String) ?? rawID
        let cover = artworkURL(from: attrs, size: 400) ?? artworkURL(from: catalogAttrs, size: 400)
        return ProviderArtist(id: resolvedID, name: name, coverURL: cover, source: .appleMusic)
    }

    nonisolated static func parseRecommendations(_ json: [String: Any], storefront: String) -> (playlists: [ProviderPlaylist], albums: [ProviderAlbum]) {
        var playlists: [ProviderPlaylist] = []
        var albums: [ProviderAlbum] = []
        let groups = json["data"] as? [[String: Any]] ?? []
        for group in groups {
            let contents = (((group["relationships"] as? [String: Any])?["contents"] as? [String: Any])?["data"] as? [[String: Any]]) ?? []
            for item in contents {
                let kind = (item["type"] as? String ?? "").lowercased()
                if kind == "playlists" || kind == "library-playlists" {
                    if let pl = parsePlaylist(item, storefront: storefront, isLibrary: kind == "library-playlists") {
                        playlists.append(pl)
                    }
                } else if kind == "albums" || kind == "library-albums" {
                    if let alb = parseAlbum(item, storefront: storefront) {
                        albums.append(alb)
                    }
                }
            }
        }
        return (playlists, albums)
    }

    nonisolated static func parseChartsResponse(_ json: [String: Any], storefront: String) -> (songs: [ProviderSong], playlists: [ProviderPlaylist], albums: [ProviderAlbum]) {
        let results = json["results"] as? [String: Any] ?? [:]
        let songCharts = results["songs"] as? [[String: Any]] ?? []
        let playlistCharts = results["playlists"] as? [[String: Any]] ?? []
        let albumCharts = results["albums"] as? [[String: Any]] ?? []

        let songs = songCharts.flatMap { ($0["data"] as? [[String: Any]] ?? []).compactMap { parseSong($0, storefront: storefront) } }
        let playlists = playlistCharts.flatMap { ($0["data"] as? [[String: Any]] ?? []).compactMap { parsePlaylist($0, storefront: storefront, isLibrary: false) } }
        let albums = albumCharts.flatMap { ($0["data"] as? [[String: Any]] ?? []).compactMap { parseAlbum($0, storefront: storefront) } }
        return (songs, playlists, albums)
    }

    nonisolated static func parseSearchResponse(_ json: [String: Any], type: NeteaseAPI.SearchType, storefront: String) -> SearchPage {
        let results = json["results"] as? [String: Any] ?? [:]
        switch type {
        case .songs:
            let node = results["songs"] as? [String: Any]
            let data = node?["data"] as? [[String: Any]] ?? []
            return SearchPage(
                songs: data.compactMap { parseSong($0, storefront: storefront) },
                artists: [], albums: [], playlists: [],
                hasMore: (node?["next"] as? String)?.isEmpty == false
            )
        case .artists:
            let node = results["artists"] as? [String: Any]
            let data = node?["data"] as? [[String: Any]] ?? []
            return SearchPage(
                songs: [],
                artists: data.compactMap { parseArtist($0, storefront: storefront) },
                albums: [], playlists: [],
                hasMore: (node?["next"] as? String)?.isEmpty == false
            )
        case .albums:
            let node = results["albums"] as? [String: Any]
            let data = node?["data"] as? [[String: Any]] ?? []
            return SearchPage(
                songs: [], artists: [],
                albums: data.compactMap { parseAlbum($0, storefront: storefront) },
                playlists: [],
                hasMore: (node?["next"] as? String)?.isEmpty == false
            )
        case .playlists:
            let node = results["playlists"] as? [String: Any]
            let data = node?["data"] as? [[String: Any]] ?? []
            return SearchPage(
                songs: [], artists: [], albums: [],
                playlists: data.compactMap { parsePlaylist($0, storefront: storefront, isLibrary: false) },
                hasMore: (node?["next"] as? String)?.isEmpty == false
            )
        }
    }
}

// MARK: - Apple Music Official TTML Syllable Lyrics Parser

enum AppleMusicTTMLParser {
    /// Extracts localized and base TTML XML payloads from Apple Music's
    /// `/syllable-lyrics` or `/lyrics` response JSON.
    static func extractTTMLPair(from json: [String: Any]) -> (localized: String?, base: String?) {
        let attrs = ((json["data"] as? [[String: Any]])?.first?["attributes"] as? [String: Any])
        let base = (attrs?["ttml"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }

        var localized: String?
        if let raw = attrs?["ttmlLocalizations"] as? String, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            localized = raw
        } else if let map = attrs?["ttmlLocalizations"] as? [String: Any] {
            let preferredKeys = ["zh-Hans-CN", "zh-Hans", "zh-CN", "ja", "en-US"]
            for key in preferredKeys {
                if let text = extractString(from: map[key]) {
                    localized = text
                    break
                }
            }
            if localized == nil {
                for value in map.values {
                    if let text = extractString(from: value) {
                        localized = text
                        break
                    }
                }
            }
        }
        return (localized, base)
    }

    private static func extractString(from value: Any?) -> String? {
        if let s = value as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return s }
        if let dict = value as? [String: Any], let s = dict["ttml"] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return s
        }
        return nil
    }

    /// Picks the richest parse between `ttmlLocalizations` and base `ttml`
    /// (preferring syllable-timed with translation, then syllable-timed, then line-timed).
    static func parseBest(localizedTTML: String?, baseTTML: String?) -> LyricResponse? {
        let candidates = [localizedTTML, baseTTML].compactMap { $0 }.compactMap(parseTTML)
        return candidates.max { score($0) < score($1) }
    }

    private static func score(_ response: LyricResponse) -> Int {
        var s = 0
        if response.yrc?.lyric?.isEmpty == false { s += 100 }
        if response.tlyric?.lyric?.isEmpty == false { s += 30 }
        if response.romalrc?.lyric?.isEmpty == false { s += 10 }
        if response.lrc?.lyric?.isEmpty == false { s += 5 }
        return s
    }

    /// Parses Apple Music TTML XML (supporting `<p>`, syllable `<span>`, header `<translations>` /
    /// `<transliterations>`, and inline `ttm:role="x-translation"` / `"x-roman"` / `"x-bg"`)
    /// into Coda's native `LyricResponse` (`lrc`, `yrc`, `tlyric`, `romalrc`).
    static func parseTTML(_ ttml: String) -> LyricResponse? {
        guard let data = ttml.data(using: .utf8) else { return nil }
        let delegate = TTMLXMLDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.lines.isEmpty else { return nil }

        var lrcLines: [String] = []
        var yrcLines: [String] = []
        var tLines: [String] = []
        var rLines: [String] = []
        var hasWordTiming = false

        for line in delegate.lines {
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            let stamp = formatLRCTimestamp(ms: line.startMS)
            lrcLines.append("\(stamp)\(text)")

            if !line.syllables.isEmpty {
                hasWordTiming = true
                let lineStart = line.startMS
                let lastEnd = line.syllables.map { $0.startMS + $0.durationMS }.max() ?? line.endMS
                let lineDur = max(1, max(line.endMS, lastEnd) - lineStart)
                let body = line.syllables.map { "(\($0.startMS),\(max(1, $0.durationMS)),0)\($0.text)" }.joined()
                yrcLines.append("[\(lineStart),\(lineDur)]\(body)")
            }

            let translation = line.inlineTranslation
                ?? line.itunesKey.flatMap { delegate.preferredTranslations[$0] ?? delegate.fallbackTranslations[$0] }
            if let t = translation?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
                tLines.append("\(stamp)\(t)")
            }

            let roman = line.inlineRomanization
                ?? line.itunesKey.flatMap { delegate.transliterations[$0] }
            if let r = roman?.trimmingCharacters(in: .whitespacesAndNewlines), !r.isEmpty {
                rLines.append("\(stamp)\(r)")
            }
        }

        guard !lrcLines.isEmpty else { return nil }
        return LyricResponse(
            lrc: .init(lyric: lrcLines.joined(separator: "\n")),
            tlyric: tLines.isEmpty ? nil : .init(lyric: tLines.joined(separator: "\n")),
            romalrc: rLines.isEmpty ? nil : .init(lyric: rLines.joined(separator: "\n")),
            yrc: hasWordTiming && !yrcLines.isEmpty ? .init(lyric: yrcLines.joined(separator: "\n")) : nil,
            ytlrc: nil,
            yromalrc: nil,
            lyricUser: nil,
            transUser: nil,
            nolyric: nil,
            uncollected: nil
        )
    }

    /// Parses TTML clock expressions (`HH:MM:SS.fff`, `MM:SS.fff`, `SS.fff`, `12.3s`, `1230ms`) to milliseconds.
    static func parseTimestampMS(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasSuffix("ms"), let value = Double(s.dropLast(2)), value.isFinite, value >= 0 {
            return Int(value.rounded())
        }
        if s.hasSuffix("s"), let value = Double(s.dropLast()), value.isFinite, value >= 0 {
            return Int((value * 1000.0).rounded())
        }
        let parts = s.split(separator: ":")
        switch parts.count {
        case 1:
            guard let sec = Double(parts[0]), sec.isFinite, sec >= 0 else { return nil }
            return Int((sec * 1000.0).rounded())
        case 2:
            guard let min = Double(parts[0]), let sec = Double(parts[1]), min.isFinite, sec.isFinite else { return nil }
            return max(0, Int(((min * 60.0) + sec) * 1000.0))
        case 3:
            guard let hr = Double(parts[0]), let min = Double(parts[1]), let sec = Double(parts[2]),
                  hr.isFinite, min.isFinite, sec.isFinite else { return nil }
            return max(0, Int((((hr * 3600.0) + (min * 60.0) + sec) * 1000.0).rounded()))
        default:
            return nil
        }
    }

    static func formatLRCTimestamp(ms: Int) -> String {
        let clamped = max(0, ms)
        let minutes = clamped / 60_000
        let seconds = (clamped % 60_000) / 1000
        let centis = (clamped % 1000) / 10
        return String(format: "[%02d:%02d.%02d]", minutes, seconds, centis)
    }
}

private final class TTMLXMLDelegate: NSObject, XMLParserDelegate {
    struct Syllable {
        var text: String
        let startMS: Int
        let durationMS: Int
    }

    struct Line {
        let startMS: Int
        let endMS: Int
        let itunesKey: String?
        var text: String
        var syllables: [Syllable]
        var inlineTranslation: String?
        var inlineRomanization: String?
    }

    private enum HeaderContainer { case none, translations, transliterations }
    private enum SpanRole { case syllable(startMS: Int, endMS: Int), translation, romanization, background, generic }

    var lines: [Line] = []
    var preferredTranslations: [String: String] = [:]
    var fallbackTranslations: [String: String] = [:]
    var transliterations: [String: String] = [:]

    private var headerContainer: HeaderContainer = .none
    private var currentTranslationIsChinese = false
    private var currentHeaderTextKey: String?
    private var currentHeaderBuffer = ""

    private var inParagraph = false
    private var pStartMS = 0
    private var pEndMS = 0
    private var pKey: String?
    private var pPlainText = ""
    private var pSyllables: [Syllable] = []
    private var pTranslation = ""
    private var pRomanization = ""

    private var spanStack: [SpanRole] = []
    private var activeSyllableText = ""
    private var pendingInterSpace = false

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        let local = localName(elementName)
        switch local {
        case "translations":
            headerContainer = .translations
        case "transliterations":
            headerContainer = .transliterations
        case "translation":
            if headerContainer == .translations {
                let lang = (attributeDict["xml:lang"] ?? attributeDict["lang"] ?? "").lowercased()
                currentTranslationIsChinese = lang.hasPrefix("zh")
            }
        case "text":
            if headerContainer != .none, let key = attributeDict["for"], !key.isEmpty {
                currentHeaderTextKey = key
                currentHeaderBuffer = ""
            }
        case "p":
            guard let begin = AppleMusicTTMLParser.parseTimestampMS(attributeDict["begin"]) else { return }
            let end = AppleMusicTTMLParser.parseTimestampMS(attributeDict["end"]) ?? (begin + 3000)
            inParagraph = true
            pStartMS = begin
            pEndMS = max(end, begin + 1)
            pKey = attributeDict["itunes:key"] ?? attributeDict["key"]
            pPlainText = ""
            pSyllables = []
            pTranslation = ""
            pRomanization = ""
            spanStack = []
            activeSyllableText = ""
            pendingInterSpace = false
        case "span":
            guard inParagraph else { return }
            let role = (attributeDict["ttm:role"] ?? attributeDict["role"] ?? "").lowercased()
            if role == "x-translation" {
                spanStack.append(.translation)
            } else if role == "x-roman" {
                spanStack.append(.romanization)
            } else if role == "x-bg" {
                spanStack.append(.background)
            } else if !isInsideAuxSpan,
                      let begin = AppleMusicTTMLParser.parseTimestampMS(attributeDict["begin"]) {
                if pendingInterSpace, !pSyllables.isEmpty {
                    if !pSyllables[pSyllables.count - 1].text.hasSuffix(" ") {
                        pSyllables[pSyllables.count - 1].text += " "
                    }
                    pPlainText += " "
                }
                pendingInterSpace = false
                let end = AppleMusicTTMLParser.parseTimestampMS(attributeDict["end"]) ?? max(pEndMS, begin + 100)
                spanStack.append(.syllable(startMS: begin, endMS: max(end, begin + 1)))
                activeSyllableText = ""
            } else {
                spanStack.append(.generic)
            }
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if currentHeaderTextKey != nil {
            currentHeaderBuffer += string
            return
        }
        guard inParagraph else { return }
        if spanStack.contains(where: { if case .background = $0 { return true }; return false }) {
            return
        }
        if spanStack.contains(where: { if case .translation = $0 { return true }; return false }) {
            pTranslation += string
            return
        }
        if spanStack.contains(where: { if case .romanization = $0 { return true }; return false }) {
            pRomanization += string
            return
        }
        if case .syllable = spanStack.last {
            activeSyllableText += string
            pPlainText += string
            return
        }
        // Defer inline spaces between spans so English words stay separated without
        // injecting spaces from XML indentation or trailing whitespace before </p>.
        if !pSyllables.isEmpty, string.allSatisfy(\.isWhitespace), !string.isEmpty {
            if !string.contains("\n") && !string.contains("\r") {
                pendingInterSpace = true
            }
        } else {
            pPlainText += string
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        let local = localName(elementName)
        switch local {
        case "translations", "transliterations":
            headerContainer = .none
            currentHeaderTextKey = nil
        case "text":
            if let key = currentHeaderTextKey {
                let value = currentHeaderBuffer
                    .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    switch headerContainer {
                    case .translations:
                        if currentTranslationIsChinese {
                            preferredTranslations[key] = value
                        } else if fallbackTranslations[key] == nil {
                            fallbackTranslations[key] = value
                        }
                    case .transliterations:
                        if transliterations[key] == nil {
                            transliterations[key] = value
                        }
                    case .none:
                        break
                    }
                }
            }
            currentHeaderTextKey = nil
            currentHeaderBuffer = ""
        case "span":
            guard inParagraph, let popped = spanStack.popLast() else { return }
            if case .syllable(let startMS, let endMS) = popped {
                let cleaned = activeSyllableText.replacingOccurrences(of: "\n", with: "")
                if !cleaned.isEmpty {
                    pSyllables.append(Syllable(text: cleaned, startMS: startMS, durationMS: max(1, endMS - startMS)))
                }
                activeSyllableText = ""
            }
        case "p":
            guard inParagraph else { return }
            inParagraph = false
            let joinedSyllables = pSyllables.map(\.text).joined()
            let lineText = (joinedSyllables.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? pPlainText : joinedSyllables)
                .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !lineText.isEmpty {
                let inlineTrans = pTranslation.trimmingCharacters(in: .whitespacesAndNewlines)
                let inlineRoma = pRomanization.trimmingCharacters(in: .whitespacesAndNewlines)
                lines.append(Line(
                    startMS: pStartMS,
                    endMS: pEndMS,
                    itunesKey: pKey,
                    text: lineText,
                    syllables: pSyllables,
                    inlineTranslation: inlineTrans.isEmpty ? nil : inlineTrans,
                    inlineRomanization: inlineRoma.isEmpty ? nil : inlineRoma
                ))
            }
        default:
            break
        }
    }

    private var isInsideAuxSpan: Bool {
        spanStack.contains {
            switch $0 {
            case .translation, .romanization, .background: return true
            case .syllable, .generic: return false
            }
        }
    }

    private func localName(_ elementName: String) -> String {
        if let idx = elementName.lastIndex(of: ":") {
            return String(elementName[elementName.index(after: idx)...]).lowercased()
        }
        return elementName.lowercased()
    }
}
