// Apple Music web authentication & AMP API transport, adapted from N20xDuli/AM-Light
// (MIT, f1defb4); see ThirdPartyNotices/AM-Light.md. Public Developer JWT extraction,
// Media-User-Token normalization, and /v1/me/account verification follow src/am_api.rs.
import CoreFoundation
import CryptoKit
import Foundation

enum AppleMusicError: LocalizedError, Equatable {
    case authRequired
    case invalidToken
    case developerTokenUnavailable(String)
    case network(String)
    case invalidResponse
    case loginCancelled

    var errorDescription: String? {
        switch self {
        case .authRequired:
            return "Apple Music 登录已失效，请重新登录或更新 Media-User-Token"
        case .invalidToken:
            return "未识别到有效的 Media-User-Token，请粘贴完整的 Token 或浏览器 Cookie"
        case .developerTokenUnavailable(let detail):
            return detail.isEmpty ? "获取 Apple Music 公开凭证失败，请检查网络后重试" : "获取 Apple Music 公开凭证失败：\(detail)"
        case .network(let detail):
            return detail.isEmpty ? "连接 Apple Music 失败，请检查网络后重试" : "连接 Apple Music 失败：\(detail)"
        case .invalidResponse:
            return "Apple Music 返回了无法识别的数据，请稍后重试"
        case .loginCancelled:
            return "已取消 Apple Music 网页登录"
        }
    }
}

/// Common Apple Music storefronts for starting the web login page.
/// The account's actual storefront is still auto-detected from MusicKit / `/v1/me/account`.
enum AppleMusicStorefront: String, CaseIterable, Identifiable, Sendable {
    case cn, hk, tw, jp, kr, us, gb, sg

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .cn: return "中国大陆 (CN)"
        case .hk: return "中国香港 (HK)"
        case .tw: return "中国台湾 (TW)"
        case .jp: return "日本 (JP)"
        case .kr: return "韩国 (KR)"
        case .us: return "美国 (US)"
        case .gb: return "英国 (GB)"
        case .sg: return "新加坡 (SG)"
        }
    }

    var shortCode: String { rawValue.uppercased() }

    static func defaultForCurrentLocale(_ locale: Locale = .current) -> Self {
        let code = locale.region?.identifier.lowercased()
        return code.flatMap(Self.init(rawValue:)) ?? .cn
    }
}

struct AppleMusicDeveloperToken: Codable, Equatable, Sendable {
    let token: String
    let kid: String?
    let exp: UInt64?

    func isValid(now: Date = Date(), leeway: TimeInterval = 120) -> Bool {
        guard !token.isEmpty else { return false }
        guard let exp else { return true }
        let nowSecs = UInt64(max(0, now.timeIntervalSince1970))
        let margin = UInt64(max(0, leeway))
        return exp > nowSecs.saturatingAdding(margin)
    }
}

struct AppleMusicVerifyResult: Equatable, Sendable {
    let developerTokenValid: Bool
    let developerTokenKID: String?
    let developerTokenExp: UInt64?
    let hasUserToken: Bool
    let normalizedTokenLength: Int
    let userTokenValid: Bool
    let detectedStorefront: String?
    let subscriptionActive: Bool?
    let nickname: String?
    let avatarURL: String?
    let profileID: String?
    let httpStatus: Int?
    let message: String

    var membership: MusicMembership {
        MusicMembership.appleMusic(subscriptionActive: subscriptionActive)
    }
}

/// Singleflight cache and fetcher for Apple Music's public web Developer JWT (`AMPWebPlay`).
actor AppleMusicDeveloperTokenStore {
    static let shared = AppleMusicDeveloperTokenStore()

    private let session: URLSession
    private let cacheURL: URL?
    private let now: @Sendable () -> Date
    private var cached: AppleMusicDeveloperToken?
    private var inFlight: Task<AppleMusicDeveloperToken, Error>?
    private var generation: UInt64 = 0

    init(configuration: URLSessionConfiguration? = nil,
         cacheURL: URL? = CodaPaths.networkCache.appendingPathComponent("apple-music-dev-token.json"),
         now: @escaping @Sendable () -> Date = { Date() }) {
        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 15
            c.urlCache = nil
            c.httpShouldSetCookies = false
            return c
        }()
        self.session = URLSession(configuration: config)
        self.cacheURL = cacheURL
        self.now = now
    }

    func invalidate() {
        cached = nil
        generation &+= 1
        inFlight?.cancel()
        inFlight = nil
        if let cacheURL {
            try? FileManager.default.removeItem(at: cacheURL)
        }
    }

    func token(forceRefresh: Bool = false, storefrontHint: String? = nil) async throws -> AppleMusicDeveloperToken {
        let currentNow = now()
        if !forceRefresh, let cached, cached.isValid(now: currentNow) {
            return cached
        }
        if !forceRefresh, let existing = inFlight {
            return try await existing.value
        }
        if forceRefresh {
            generation &+= 1
            inFlight?.cancel()
            inFlight = nil
        }

        let startGen = generation
        let task = Task<AppleMusicDeveloperToken, Error> {
            try await self.fetchToken(forceRefresh: forceRefresh, storefrontHint: storefrontHint)
        }
        inFlight = task
        defer {
            if generation == startGen { inFlight = nil }
        }
        let fetched = try await task.value
        if generation == startGen {
            cached = fetched
        }
        return fetched
    }

    private func fetchToken(forceRefresh: Bool, storefrontHint: String?) async throws -> AppleMusicDeveloperToken {
        let currentNow = now()
        if !forceRefresh, let cacheURL,
           let data = try? Data(contentsOf: cacheURL),
           let disk = try? JSONDecoder().decode(AppleMusicDeveloperToken.self, from: data),
           disk.isValid(now: currentNow) {
            return disk
        }

        var storefronts: [String] = []
        if let hint = AppleMusicAuth.normalizeStorefront(storefrontHint) {
            storefronts.append(hint)
        }
        for fallback in ["cn", "us"] where !storefronts.contains(fallback) {
            storefronts.append(fallback)
        }

        var errors: [String] = []
        for sf in storefronts {
            try Task.checkCancellation()
            let pageURLString = "\(AppleMusicAuth.webOrigin)/\(sf)/browse"
            guard let pageURL = URL(string: pageURLString) else { continue }
            var pageRequest = URLRequest(url: pageURL)
            pageRequest.setValue(AppleMusicAuth.webUserAgent, forHTTPHeaderField: "User-Agent")

            let html: String
            do {
                let (data, response) = try await session.data(for: pageRequest)
                guard let http = response as? HTTPURLResponse else {
                    errors.append("\(pageURLString): 无效响应")
                    continue
                }
                guard (200..<300).contains(http.statusCode) else {
                    errors.append("\(pageURLString): HTTP \(http.statusCode)")
                    continue
                }
                html = String(decoding: data, as: UTF8.self)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                errors.append("\(pageURLString): \(error.localizedDescription)")
                continue
            }

            let bundlePaths = AppleMusicAuth.extractBundlePaths(from: html)
            if bundlePaths.isEmpty {
                errors.append("\(pageURLString): 未找到 index-*.js bundle")
                continue
            }

            for bundlePath in bundlePaths {
                try Task.checkCancellation()
                let bundleURLString = bundlePath.hasPrefix("http://") || bundlePath.hasPrefix("https://")
                    ? bundlePath
                    : "\(AppleMusicAuth.webOrigin)\(bundlePath)"
                guard let bundleURL = URL(string: bundleURLString) else { continue }
                var jsRequest = URLRequest(url: bundleURL)
                jsRequest.setValue(AppleMusicAuth.webUserAgent, forHTTPHeaderField: "User-Agent")

                let jsText: String
                do {
                    let (data, response) = try await session.data(for: jsRequest)
                    guard let http = response as? HTTPURLResponse else {
                        errors.append("\(bundleURLString): 无效响应")
                        continue
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        errors.append("\(bundleURLString): HTTP \(http.statusCode)")
                        continue
                    }
                    jsText = String(decoding: data, as: UTF8.self)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    errors.append("\(bundleURLString): \(error.localizedDescription)")
                    continue
                }

                if let token = AppleMusicAuth.extractBestDeveloperToken(from: jsText, now: now()) {
                    persistToDisk(token)
                    return token
                }
                errors.append("\(bundleURLString): bundle 中未匹配到有效 Developer JWT")
            }
        }

        throw AppleMusicError.developerTokenUnavailable(errors.joined(separator: " | "))
    }

    private func persistToDisk(_ token: AppleMusicDeveloperToken) {
        guard let cacheURL, let data = try? JSONEncoder().encode(token) else { return }
        try? FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: cacheURL, options: .atomic)
    }
}

/// Manages the signed-in Apple Music web session (`Media-User-Token` + storefront)
/// and authenticated requests to `amp-api.music.apple.com`.
@MainActor
final class AppleMusicAuth {
    static let shared = AppleMusicAuth(persistsSession: true)

    nonisolated static let ampAPIBase = "https://amp-api.music.apple.com/"
    nonisolated static let webOrigin = "https://music.apple.com"
    nonisolated static let webUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let credentialKey = "appleMusic.session.v1"

    private let session: URLSession
    private let persistsSession: Bool
    private let developerTokenStore: AppleMusicDeveloperTokenStore
    private(set) var credentials: [String: String] = [:]
    private(set) var revision = UUID()

    var userID: String { credentials["userid"] ?? "" }
    var nickname: String { credentials["nickname"] ?? "" }
    var storefront: String { Self.normalizeStorefront(credentials["storefront"]) ?? "cn" }
    var mediaUserToken: String { credentials["media_user_token"] ?? "" }
    var avatarURL: String? { credentials["avatar"].flatMap { $0.isEmpty ? nil : $0 } }
    var isLoggedIn: Bool { Self.validSession(credentials) }

    init(configuration: URLSessionConfiguration? = nil,
         persistsSession: Bool = false,
         developerTokenStore: AppleMusicDeveloperTokenStore? = nil) {
        let config = configuration ?? {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 15
            c.urlCache = nil
            c.httpShouldSetCookies = false
            return c
        }()
        self.session = URLSession(configuration: config)
        self.persistsSession = persistsSession
        if let developerTokenStore {
            self.developerTokenStore = developerTokenStore
        } else if persistsSession {
            self.developerTokenStore = .shared
        } else {
            self.developerTokenStore = AppleMusicDeveloperTokenStore(configuration: configuration, cacheURL: nil)
        }
        if persistsSession,
           let saved = ProviderCredentialDefaults.shared.dictionary(forKey: Self.credentialKey) as? [String: String],
           Self.validSession(saved) {
            credentials = saved
        }
    }

    // MARK: - Session persistence

    func restore(_ value: [String: String]) throws {
        guard Self.validSession(value) else { throw AppleMusicError.authRequired }
        var normalized = value
        normalized["media_user_token"] = Self.normalizeUserToken(value["media_user_token"] ?? "")
        if let sf = Self.normalizeStorefront(value["storefront"]) {
            normalized["storefront"] = sf
        }
        if persistsSession, !ProviderCredentialDefaults.shared.set(normalized, forKey: Self.credentialKey) {
            throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1)
        }
        let sessionChanged = credentials["userid"] != normalized["userid"]
            || credentials["media_user_token"] != normalized["media_user_token"]
        let storefrontChanged = credentials["storefront"] != normalized["storefront"]
        if sessionChanged {
            revision = UUID()
        }
        credentials = normalized
        if persistsSession && (sessionChanged || storefrontChanged) {
            AppleMusicWebPlayer.shared.handleActiveAccountChanged(
                mediaUserToken: normalized["media_user_token"] ?? "",
                storefront: normalized["storefront"]
            )
        }
    }

    func logout() throws {
        if persistsSession {
            ProviderCredentialDefaults.shared.removeObject(forKey: Self.credentialKey)
            if let error = ProviderCredentialDefaults.shared.lastError {
                throw MusicProviderError.storage(error)
            }
        }
        credentials = [:]
        revision = UUID()
        if persistsSession {
            AppleMusicWebPlayer.shared.handleLogout()
        }
    }

    // MARK: - Verification & Authentication

    func developerToken(forceRefresh: Bool = false, storefrontHint: String? = nil) async throws -> AppleMusicDeveloperToken {
        try await developerTokenStore.token(forceRefresh: forceRefresh, storefrontHint: storefrontHint ?? storefront)
    }

    func invalidateDeveloperTokenCache() async {
        await developerTokenStore.invalidate()
    }

    /// Port of AM-Light `verify_am_auth`: validates a `Media-User-Token` against
    /// `/v1/me/account?meta=subscription` (refreshing the Developer JWT once on 401),
    /// falling back to `/v1/me/recommendations?limit=1` if `/v1/me/account` is restricted.
    func verify(userToken: String?, storefrontHint: String? = nil) async throws -> AppleMusicVerifyResult {
        let dev: AppleMusicDeveloperToken
        do {
            dev = try await developerTokenStore.token(forceRefresh: false, storefrontHint: storefrontHint)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return AppleMusicVerifyResult(
                developerTokenValid: false,
                developerTokenKID: nil,
                developerTokenExp: nil,
                hasUserToken: false,
                normalizedTokenLength: 0,
                userTokenValid: false,
                detectedStorefront: nil,
                subscriptionActive: nil,
                nickname: nil,
                avatarURL: nil,
                profileID: nil,
                httpStatus: nil,
                message: error.localizedDescription
            )
        }

        let normalized = userToken.map(Self.normalizeUserToken) ?? ""
        guard !normalized.isEmpty else {
            return AppleMusicVerifyResult(
                developerTokenValid: true,
                developerTokenKID: dev.kid,
                developerTokenExp: dev.exp,
                hasUserToken: false,
                normalizedTokenLength: 0,
                userTokenValid: false,
                detectedStorefront: nil,
                subscriptionActive: nil,
                nickname: nil,
                avatarURL: nil,
                profileID: nil,
                httpStatus: nil,
                message: "Developer JWT 获取正常；未提供 Media-User-Token"
            )
        }

        var activeDev = dev
        let accountURL = try Self.buildAMPURL(path: "v1/me/account?meta=subscription")
        var (status, data) = try await sendAMPGET(url: accountURL, devToken: activeDev.token, userToken: normalized)

        if status == 401 {
            await developerTokenStore.invalidate()
            if let fresh = try? await developerTokenStore.token(forceRefresh: true, storefrontHint: storefrontHint) {
                activeDev = fresh
                let retry = try await sendAMPGET(url: accountURL, devToken: fresh.token, userToken: normalized)
                status = retry.0
                data = retry.1
            }
        }

        if (200..<300).contains(status) {
            let parsed = Self.parseAccountResponse(data)
            let detectedSF = parsed.storefront ?? Self.normalizeStorefront(storefrontHint)
            let social = await fetchOptionalSocialProfile(devToken: activeDev.token, userToken: normalized)
            let resolvedSF = detectedSF ?? social?.storefront
            let message: String
            switch (resolvedSF, parsed.subscriptionActive) {
            case (let sf?, true):
                message = "验证成功：已连接 Apple Music（区域 \(sf.uppercased())，订阅有效）"
            case (let sf?, false):
                message = "验证成功：已连接 Apple Music 账户（区域 \(sf.uppercased())，未订阅）"
            case (let sf?, nil):
                message = "验证成功：已连接 Apple Music 账户（区域 \(sf.uppercased())）"
            default:
                message = "验证成功：Media-User-Token 有效"
            }

            return AppleMusicVerifyResult(
                developerTokenValid: true,
                developerTokenKID: activeDev.kid,
                developerTokenExp: activeDev.exp,
                hasUserToken: true,
                normalizedTokenLength: normalized.utf8.count,
                userTokenValid: true,
                detectedStorefront: resolvedSF,
                subscriptionActive: parsed.subscriptionActive,
                nickname: social?.nickname,
                avatarURL: social?.avatarURL,
                profileID: social?.profileID,
                httpStatus: status,
                message: message
            )
        }

        // Fallback check against /v1/me/recommendations when /v1/me/account is restricted.
        let recURL = try Self.buildAMPURL(path: "v1/me/recommendations?l=zh-Hans-CN&limit=1")
        let (recStatus, recData) = try await sendAMPGET(url: recURL, devToken: activeDev.token, userToken: normalized)
        if (200..<300).contains(recStatus) {
            let social = await fetchOptionalSocialProfile(devToken: activeDev.token, userToken: normalized)
            let resolvedSF = Self.normalizeStorefront(storefrontHint) ?? social?.storefront
            return AppleMusicVerifyResult(
                developerTokenValid: true,
                developerTokenKID: activeDev.kid,
                developerTokenExp: activeDev.exp,
                hasUserToken: true,
                normalizedTokenLength: normalized.utf8.count,
                userTokenValid: true,
                detectedStorefront: resolvedSF,
                subscriptionActive: nil,
                nickname: social?.nickname,
                avatarURL: social?.avatarURL,
                profileID: social?.profileID,
                httpStatus: recStatus,
                message: "验证成功：已可访问个人推荐与资料库接口"
            )
        }

        let detail = Self.formatAppleAPIError(status: recStatus, body: String(decoding: recData, as: UTF8.self))
        let hint = (recStatus == 401 || recStatus == 403 || status == 401 || status == 403)
            ? "Media-User-Token 无效或已过期，请使用网页登录或重新复制完整的 media-user-token"
            : "Apple Music 个性化接口返回异常"

        return AppleMusicVerifyResult(
            developerTokenValid: true,
            developerTokenKID: activeDev.kid,
            developerTokenExp: activeDev.exp,
            hasUserToken: true,
            normalizedTokenLength: normalized.utf8.count,
            userTokenValid: false,
            detectedStorefront: nil,
            subscriptionActive: nil,
            nickname: nil,
            avatarURL: nil,
            profileID: nil,
            httpStatus: recStatus,
            message: "\(hint)（\(detail)）"
        )
    }

    /// Normalizes, verifies, and packages an Apple Music credential dictionary ready for `MusicAccountManager`.
    func authenticate(rawToken: String,
                      storefrontHint: String? = nil) async throws -> (credentials: [String: String], nickname: String, result: AppleMusicVerifyResult) {
        let normalized = Self.normalizeUserToken(rawToken)
        guard !normalized.isEmpty, Self.looksLikeMediaUserToken(rawToken) else {
            throw AppleMusicError.invalidToken
        }
        let result = try await verify(userToken: normalized, storefrontHint: storefrontHint)
        guard result.developerTokenValid else {
            throw AppleMusicError.developerTokenUnavailable(result.message)
        }
        guard result.userTokenValid else {
            throw AppleMusicError.authRequired
        }
        let storefront = result.detectedStorefront ?? Self.normalizeStorefront(storefrontHint) ?? "cn"
        let userID = Self.accountIdentifier(for: normalized, storefront: storefront, profileID: result.profileID)
        let nickname = result.nickname.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultNickname(storefront: storefront)
        var creds: [String: String] = [
            "media_user_token": normalized,
            "userid": userID,
            "storefront": storefront,
            "nickname": nickname,
        ]
        if let avatar = result.avatarURL, !avatar.isEmpty {
            creds["avatar"] = avatar
        }
        return (creds, nickname, result)
    }

    func validity(credentials: [String: String]) async -> MusicAccountValidity {
        guard Self.validSession(credentials) else { return .invalid }
        do {
            let result = try await verify(userToken: credentials["media_user_token"], storefrontHint: credentials["storefront"])
            if !result.developerTokenValid { return .unknown }
            if result.userTokenValid { return .valid }
            if let code = result.httpStatus, code == 401 || code == 403 { return .invalid }
            return .unknown
        } catch is CancellationError {
            return .unknown
        } catch {
            return .unknown
        }
    }

    func membership(credentials: [String: String]) async throws -> MusicMembership {
        guard Self.validSession(credentials) else { throw AppleMusicError.authRequired }
        let result = try await verify(userToken: credentials["media_user_token"], storefrontHint: credentials["storefront"])
        guard result.developerTokenValid else { throw AppleMusicError.developerTokenUnavailable(result.message) }
        guard result.userTokenValid else { throw AppleMusicError.authRequired }
        return result.membership
    }

    /// Reusable authenticated transport for `amp-api.music.apple.com` endpoints.
    func sendAMPRequest(path: String,
                        method: String = "GET",
                        body: Data? = nil,
                        credentials overrideCredentials: [String: String]? = nil,
                        storefrontHint: String? = nil) async throws -> (statusCode: Int, data: Data) {
        let url = try Self.buildAMPURL(path: path)
        let activeCreds = overrideCredentials ?? (isLoggedIn ? credentials : nil)
        let token = activeCreds?["media_user_token"].map(Self.normalizeUserToken)
        if url.path.contains("/v1/me/"), (token ?? "").isEmpty {
            throw AppleMusicError.authRequired
        }
        let hint = storefrontHint ?? activeCreds?["storefront"]
        var dev = try await developerTokenStore.token(forceRefresh: false, storefrontHint: hint)
        var (status, data) = try await performAMPRequest(url: url, method: method, body: body, devToken: dev.token, userToken: token)
        if status == 401 {
            await developerTokenStore.invalidate()
            dev = try await developerTokenStore.token(forceRefresh: true, storefrontHint: hint)
            let retry = try await performAMPRequest(url: url, method: method, body: body, devToken: dev.token, userToken: token)
            status = retry.0
            data = retry.1
        }
        return (status, data)
    }

    // MARK: - Transport helpers

    private func sendAMPGET(url: URL, devToken: String, userToken: String?) async throws -> (Int, Data) {
        try await performAMPRequest(url: url, method: "GET", body: nil, devToken: devToken, userToken: userToken)
    }

    private func performAMPRequest(url: URL, method: String, body: Data?, devToken: String, userToken: String?) async throws -> (Int, Data) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(devToken)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.webOrigin, forHTTPHeaderField: "Origin")
        request.setValue("\(Self.webOrigin)/", forHTTPHeaderField: "Referer")
        request.setValue(Self.webUserAgent, forHTTPHeaderField: "User-Agent")
        if let userToken, !userToken.isEmpty {
            request.setValue(userToken, forHTTPHeaderField: "Media-User-Token")
            if method != "GET" {
                request.setValue(userToken, forHTTPHeaderField: "Music-User-Token")
            }
        }
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        } else if method == "POST" {
            request.setValue("0", forHTTPHeaderField: "Content-Length")
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                throw AppleMusicError.invalidResponse
            }
            return (http.statusCode, data)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as AppleMusicError {
            throw error
        } catch {
            throw AppleMusicError.network(error.localizedDescription)
        }
    }

    /// Best-effort social profile lookup for nickname / avatar. Never fails login when unavailable.
    private func fetchOptionalSocialProfile(devToken: String,
                                            userToken: String) async -> (profileID: String?, nickname: String?, avatarURL: String?, storefront: String?)? {
        guard let url = try? Self.buildAMPURL(path: "v1/me/social/profile") else { return nil }
        guard let (status, data) = try? await sendAMPGET(url: url, devToken: devToken, userToken: userToken),
              (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return Self.parseSocialProfileResponse(json)
    }

    // MARK: - Pure parsing & validation (unit-tested)

    nonisolated static func buildAMPURL(path: String) throws -> URL {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AppleMusicError.invalidResponse }
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            guard trimmed.hasPrefix(ampAPIBase), let url = URL(string: trimmed) else {
                throw AppleMusicError.invalidResponse
            }
            return url
        }
        let relative = trimmed.drop(while: { $0 == "/" })
        guard let url = URL(string: "\(ampAPIBase)\(relative)"),
              url.host?.lowercased() == "amp-api.music.apple.com" else {
            throw AppleMusicError.invalidResponse
        }
        return url
    }

    nonisolated static func normalizeStorefront(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard (2...4).contains(cleaned.count), cleaned.allSatisfy({ $0.isASCII && $0.isLetter }) else {
            return nil
        }
        return cleaned
    }

    /// Normalizes user input into a clean `Media-User-Token` header value.
    /// Supports raw token, `media-user-token=...`, full HTTP `Cookie:` strings,
    /// `Media-User-Token: ...` headers, surrounding quotes/newlines, and URL-encoding.
    nonisolated static func normalizeUserToken(_ raw: String) -> String {
        let quoteSet = CharacterSet(charactersIn: "\"'")
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: quoteSet)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        var extracted = trimmed
        if trimmed.lowercased().contains("media-user-token") {
            let separators = CharacterSet(charactersIn: ";\n\r")
            for part in trimmed.components(separatedBy: separators) {
                var segment = part.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !segment.isEmpty else { continue }
                if segment.lowercased().hasPrefix("cookie:") {
                    segment = String(segment.dropFirst("cookie:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                }
                if let sepIndex = segment.firstIndex(where: { $0 == "=" || $0 == ":" }) {
                    let key = segment[..<sepIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                    let value = segment[segment.index(after: sepIndex)...].trimmingCharacters(in: .whitespacesAndNewlines)
                    if key.caseInsensitiveCompare("media-user-token") == .orderedSame {
                        extracted = value
                        break
                    }
                }
            }
        }

        var cleaned = extracted.trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasSuffix(";") {
            cleaned.removeLast()
        }
        cleaned = cleaned
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: quoteSet)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return "" }

        let decoded: String
        if cleaned.contains("%"), let unescaped = cleaned.removingPercentEncoding {
            decoded = unescaped
        } else {
            decoded = cleaned
        }

        let stripped = decoded
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: quoteSet)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(stripped.unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F })
    }

    nonisolated static func looksLikeMediaUserToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.lowercased().contains("media-user-token") {
            let norm = normalizeUserToken(trimmed)
            return norm.count >= 40 && !norm.contains(where: \.isWhitespace)
        }
        let norm = normalizeUserToken(trimmed)
        guard norm.count >= 56, !norm.contains(where: \.isWhitespace) else { return false }
        return norm.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            let isAlnum = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
            let isTokenPunct = v == 0x2B || v == 0x2F || v == 0x3D || v == 0x2E || v == 0x2D || v == 0x5F || v == 0x3A
            return isAlnum || isTokenPunct
        }
    }

    nonisolated static func maskUserTokenPreview(_ token: String) -> String {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let chars = Array(trimmed)
        if chars.count <= 18 {
            return String(chars.prefix(4)) + "••••"
        }
        return String(chars.prefix(10)) + "••••••••" + String(chars.suffix(6))
    }

    nonisolated static func validSession(_ value: [String: String]) -> Bool {
        guard let userID = value["userid"], !userID.isEmpty, userID != "0",
              let rawToken = value["media_user_token"] else { return false }
        let token = normalizeUserToken(rawToken)
        guard !token.isEmpty, token.count >= 40, token.utf8.count <= 4096 else { return false }
        return !token.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F || CharacterSet.whitespacesAndNewlines.contains($0) }
    }

    nonisolated static func accountIdentifier(for normalizedToken: String, storefront: String?, profileID: String?) -> String {
        if let profileID {
            let cleaned = profileID.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleaned.isEmpty, cleaned != "0", cleaned.lowercased() != "me" {
                return cleaned
            }
        }
        let digest = SHA256.hash(data: Data(normalizedToken.utf8))
        let hex = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        let sf = normalizeStorefront(storefront) ?? "am"
        return "\(sf)-\(hex)"
    }

    nonisolated static func defaultNickname(storefront: String?) -> String {
        if let sf = normalizeStorefront(storefront) {
            return "Apple Music (\(sf.uppercased()))"
        }
        return "Apple Music 用户"
    }

    nonisolated static func extractBundlePaths(from html: String) -> [String] {
        let ns = html as NSString
        let matches = AppleMusicPatterns.scriptBundle.matches(in: html, range: NSRange(location: 0, length: ns.length))
        var paths: [String] = []
        var seen = Set<String>()
        for match in matches where match.numberOfRanges > 1 {
            let path = ns.substring(with: match.range(at: 1))
            if seen.insert(path).inserted {
                paths.append(path)
            }
        }
        return paths
    }

    nonisolated static func extractBestDeveloperToken(from bundleText: String, now: Date = Date()) -> AppleMusicDeveloperToken? {
        let nowSecs = UInt64(max(0, now.timeIntervalSince1970))
        let ns = bundleText as NSString
        let matches = AppleMusicPatterns.jwt.matches(in: bundleText, range: NSRange(location: 0, length: ns.length))

        var seen = Set<String>()
        var best: (score: Int, token: AppleMusicDeveloperToken)?

        for match in matches {
            let raw = ns.substring(with: match.range)
            guard seen.insert(raw).inserted else { continue }
            let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3,
                  let header = decodeJWTJSON(String(parts[0])),
                  let payload = decodeJWTJSON(String(parts[1])) else { continue }

            let exp = (payload["exp"] as? NSNumber).flatMap { $0.int64Value > 0 ? UInt64($0.int64Value) : nil }
            if let exp, exp <= nowSecs.saturatingAdding(60) {
                continue
            }

            var score = 0
            if payload["iss"] as? String == "AMPWebPlay" { score += 100 }
            let kid = header["kid"] as? String
            if kid == "WebPlayKid" { score += 50 }
            if header["alg"] as? String == "ES256" { score += 20 }
            if header["typ"] as? String == "JWT" { score += 10 }
            if exp != nil { score += 5 }

            let candidate = AppleMusicDeveloperToken(token: raw, kid: kid, exp: exp)
            if best == nil || score > best!.score {
                best = (score, candidate)
            }
        }
        return best?.token
    }

    nonisolated private static func decodeJWTJSON(_ segment: String) -> [String: Any]? {
        var base64 = segment
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return json
    }

    nonisolated static func parseAccountResponse(_ data: Data) -> (storefront: String?, subscriptionActive: Bool?) {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        let firstData = (json["data"] as? [[String: Any]])?.first
        let dataAttrs = firstData?["attributes"] as? [String: Any]
        let meta = json["meta"] as? [String: Any]
        let metaSub = meta?["subscription"] as? [String: Any]

        let storefrontRaw = ((dataAttrs?["storefront"] as? [String: Any])?["id"] as? String)
            ?? (metaSub?["storefront"] as? String)
        let storefront = normalizeStorefront(storefrontRaw)

        let active = jsonBool(metaSub?["active"]) ?? jsonBool(dataAttrs?["active"])
        return (storefront, active)
    }

    nonisolated static func parseSocialProfileResponse(_ json: [String: Any]) -> (profileID: String?, nickname: String?, avatarURL: String?, storefront: String?)? {
        let firstData = (json["data"] as? [[String: Any]])?.first
        let attrs = firstData?["attributes"] as? [String: Any]
            ?? ((((json["resources"] as? [String: Any])?["personal-social-profiles"] as? [String: Any])?["me"] as? [String: Any])?["attributes"] as? [String: Any])
        let profileID = (firstData?["id"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let name = (attrs?["name"] as? String ?? attrs?["handle"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let artworkURL = ((attrs?["artwork"] as? [String: Any])?["url"] as? String)
            .map { $0.replacingOccurrences(of: "{w}", with: "240").replacingOccurrences(of: "{h}", with: "240") }
        var storefront: String?
        if let href = firstData?["href"] as? String,
           let range = href.range(of: "/v1/social/") {
            let tail = href[range.upperBound...]
            storefront = normalizeStorefront(tail.split(separator: "/").first.map(String.init))
        }
        guard profileID != nil || (name?.isEmpty == false) || artworkURL != nil || storefront != nil else {
            return nil
        }
        return (profileID, name?.isEmpty == false ? name : nil, artworkURL, storefront)
    }

    nonisolated static func formatAppleAPIError(status: Int, body: String) -> String {
        if let data = body.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let errors = json["errors"] as? [[String: Any]],
           let first = errors.first {
            let title = (first["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = (first["detail"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let combined = [title, detail].filter { !$0.isEmpty }.joined(separator: " - ")
            if !combined.isEmpty {
                return "Apple Music API HTTP \(status) (\(combined))"
            }
        }
        let snippet = String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(180))
        return snippet.isEmpty ? "Apple Music API HTTP \(status)" : "Apple Music API HTTP \(status): \(snippet)"
    }

    nonisolated private static func jsonBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        #if canImport(CoreFoundation)
        guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        #endif
        return number.boolValue
    }
}

extension MusicMembership {
    static func appleMusic(subscriptionActive: Bool?) -> Self {
        switch subscriptionActive {
        case true: return .appleMusicSubscriber
        case false: return .none
        case nil: return .unknown
        }
    }
}

private enum AppleMusicPatterns {
    static let scriptBundle = try! NSRegularExpression(pattern: #"(?:https://music\.apple\.com)?(/assets/index[^"'\s<>]+\.js)"#)
    static let jwt = try! NSRegularExpression(pattern: #"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#)
}

private extension UInt64 {
    func saturatingAdding(_ other: UInt64) -> UInt64 {
        let (sum, overflow) = addingReportingOverflow(other)
        return overflow ? UInt64.max : sum
    }
}
