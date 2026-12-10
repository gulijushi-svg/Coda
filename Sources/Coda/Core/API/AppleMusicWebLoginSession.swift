// Native WKWebView interactive login session for Apple Music (`music.apple.com`),
// porting AM-Light's MusicKit JS token capture (`src/web_am_player.rs`) to macOS and iOS
// without spawning an external Chromium/Edge browser.
import Combine
import Foundation
import WebKit

/// Persistent WebKit data store shared between interactive Apple Music web login
/// (`AppleMusicWebLoginSession`) and background MusicKit JS playback (`AppleMusicWebPlayer`),
/// keeping FairPlay DRM sessions, Apple ID cookies, and `music.apple.com` storage intact
/// across app launches.
@MainActor
enum AppleMusicWebDataStore {
    enum CookieSyncOutcome: Equatable, Sendable {
        case alreadyMatched
        case seeded
        case replacedAndSeeded
        case skippedInvalidToken
    }

    /// Always uses `WKWebsiteDataStore.default()` so WebKit FairPlay EME, Apple ID
    /// cross-origin cookies, and `idmsa.apple.com` sign-in popups share the exact
    /// persistent profile across login and playback on all macOS and iOS versions.
    static func shared() -> WKWebsiteDataStore {
        .default()
    }

    /// Removes stored Apple Music cookies, localStorage, and WebKit records from the store,
    /// strictly scoped to Apple domains (`apple.com`, `icloud.com`, `mzstatic.com`).
    static func clearAppleMusicData(in store: WKWebsiteDataStore? = nil) async {
        let target = store ?? shared()
        let allTypes = WKWebsiteDataStore.allWebsiteDataTypes()

        let records = await withCheckedContinuation { (continuation: CheckedContinuation<[WKWebsiteDataRecord], Never>) in
            target.fetchDataRecords(ofTypes: allTypes) { records in
                continuation.resume(returning: records)
            }
        }
        let matching = records.filter { isAppleMusicRecordName($0.displayName) }
        if !matching.isEmpty {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                target.removeData(ofTypes: allTypes, for: matching) {
                    continuation.resume()
                }
            }
        }
        let cookies = await allCookies(in: target)
        for cookie in cookies where isAppleMusicCookieDomain(cookie.domain) {
            await deleteCookie(cookie, in: target)
        }
    }

    /// Ensures the shared WebKit store carries `media-user-token` for `music.apple.com`:
    /// - If the exact token already exists (e.g. from interactive web login), preserves all
    ///   Apple ID / MusicKit cookies and storage untouched.
    /// - If a different account's token exists, clears stale Apple Music web data first, then seeds.
    /// - If no token exists yet (e.g. upgrade from an older build), seeds it.
    @discardableResult
    static func syncMediaUserToken(_ rawToken: String, in store: WKWebsiteDataStore? = nil) async -> CookieSyncOutcome {
        let normalized = AppleMusicAuth.normalizeUserToken(rawToken)
        guard normalized.count >= 40 else { return .skippedInvalidToken }
        let target = store ?? shared()
        let cookies = await allCookies(in: target)
        if let existing = AppleMusicWebLoginSession.extractMediaUserToken(from: cookies) {
            if existing == normalized {
                return .alreadyMatched
            }
            await clearAppleMusicData(in: target)
            if let cookie = makeMediaUserTokenCookie(token: normalized) {
                await setCookie(cookie, in: target)
            }
            return .replacedAndSeeded
        }
        if let cookie = makeMediaUserTokenCookie(token: normalized) {
            await setCookie(cookie, in: target)
        }
        return .seeded
    }

    static func allCookies(in store: WKWebsiteDataStore) async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            store.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    private static func setCookie(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.httpCookieStore.setCookie(cookie) {
                continuation.resume()
            }
        }
    }

    private static func deleteCookie(_ cookie: HTTPCookie, in store: WKWebsiteDataStore) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            store.httpCookieStore.delete(cookie) {
                continuation.resume()
            }
        }
    }

    // MARK: - Pure helpers (unit-tested)

    nonisolated static func makeMediaUserTokenCookie(token: String, now: Date = Date()) -> HTTPCookie? {
        let normalized = AppleMusicAuth.normalizeUserToken(token)
        guard normalized.count >= 40 else { return nil }
        return HTTPCookie(properties: [
            .name: "media-user-token",
            .value: normalized,
            .domain: ".music.apple.com",
            .path: "/",
            .secure: "TRUE",
            .expires: now.addingTimeInterval(180 * 86_400),
        ])
    }

    nonisolated static func isAppleMusicRecordName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower == "apple.com" || lower.hasSuffix(".apple.com")
            || lower == "icloud.com" || lower.hasSuffix(".icloud.com")
            || lower == "mzstatic.com" || lower.hasSuffix(".mzstatic.com")
    }

    nonisolated static func isAppleMusicCookieDomain(_ domain: String) -> Bool {
        let cleaned = domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        return isAppleMusicRecordName(cleaned)
    }
}

/// Interactive WebKit session for Apple ID sign-in on `music.apple.com`.
///
/// Ported from AM-Light's `web_am_player.rs` interactive login flow:
/// 1. Always runs in the shared persistent `AppleMusicWebDataStore` (`WKWebsiteDataStore.default()`).
/// 2. Waits until `window.MusicKit.getInstance().isAuthorized === true` stays stable for at least
///    `1.5s` (instead of tearing down the WebView the instant a cookie appears).
/// 3. Hands the live, already-authorized `WKWebView` directly to `AppleMusicWebPlayer` via
///    `detachAuthenticatedWebView()` so FairPlay DRM and MusicKit JS playback start immediately
///    with zero cold-start cookie loss.
@MainActor
final class AppleMusicWebLoginSession: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    struct CapturedCredential: Equatable, Sendable {
        let userToken: String
        let storefront: String?
    }

    struct MusicKitPollState: Equatable, Sendable {
        let ready: Bool
        let authorized: Bool
        let storefront: String?
        let userToken: String?
    }

    /// Mirrors AM-Light's 1.5s stability gate after `mk.isAuthorized` flips true so Apple ID
    /// cookies, localStorage, and MusicKit JS state settle before handing off the WebView.
    nonisolated static let authorizationSettleDelay: TimeInterval = 1.5
    private static let cookieAuthReloadDelay: TimeInterval = 4.0

    let webView: WKWebView
    @Published private(set) var popupWebView: WKWebView?
    @Published private(set) var isLoading = true
    @Published private(set) var statusText = "正在加载 Apple Music 网页端…"
    @Published private(set) var captured: CapturedCredential?
    @Published private(set) var isDetached = false

    private let storefront: String
    private var pollTask: Task<Void, Never>?
    private var rejectedTokens: Set<String> = []
    private var closed = false
    private var lastKnownStorefront: String?
    private var authorizedSince: TimeInterval?
    private var cookieWithoutAuthSince: TimeInterval?
    private var didAutoReloadForAuth = false

    init(storefront: String = "cn") {
        let sf = AppleMusicAuth.normalizeStorefront(storefront) ?? "cn"
        self.storefront = sf
        self.lastKnownStorefront = sf

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = AppleMusicWebDataStore.shared()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        #if os(iOS)
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.allowsInlineMediaPlayback = true
        configuration.allowsPictureInPictureMediaPlayback = false
        #endif
        configuration.userContentController.addUserScript(AppleMusicWebPlayer.mediaSessionGuardUserScript())

        self.webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1024, height: 768), configuration: configuration)
        super.init()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        #if DEBUG
        if #available(macOS 13.3, iOS 16.4, *) {
            webView.isInspectable = true
        }
        #endif
    }

    func start() {
        guard !closed else { return }
        loadHome()
        startPolling()
    }

    func reload() {
        guard !closed else { return }
        isLoading = true
        authorizedSince = nil
        cookieWithoutAuthSince = nil
        didAutoReloadForAuth = false
        statusText = "正在重新加载 Apple Music 网页端…"
        if webView.url == nil {
            loadHome()
        } else {
            webView.reload()
        }
    }

    func dismissPopup() {
        guard let popup = popupWebView else { return }
        popup.stopLoading()
        popup.navigationDelegate = nil
        popup.uiDelegate = nil
        popupWebView = nil
        Task { await probeForToken(manual: false) }
    }

    /// Resumes polling when an earlier candidate token failed verification.
    func resumeAfterVerificationFailure(rejectedToken: String? = nil) {
        guard !closed, !isDetached else { return }
        if let rejectedToken, !rejectedToken.isEmpty {
            rejectedTokens.insert(rejectedToken)
        }
        captured = nil
        authorizedSince = nil
        cookieWithoutAuthSince = nil
        didAutoReloadForAuth = false
        statusText = "请在网页中重新完成 Apple ID 登录"
        startPolling()
    }

    /// Manually checks both `window.MusicKit.getInstance()` and the persistent cookie store.
    func checkNow() {
        guard !closed, !isDetached else { return }
        statusText = "正在检测登录状态…"
        Task { await probeForToken(manual: true) }
    }

    /// Transfers ownership of the live, already-authorized `WKWebView` to `AppleMusicWebPlayer`
    /// without calling `stopLoading()`, detaching it from the login sheet container cleanly first.
    func detachAuthenticatedWebView() -> WKWebView? {
        guard !closed, !isDetached else { return nil }
        isDetached = true
        closed = true
        pollTask?.cancel()
        pollTask = nil
        if let popup = popupWebView {
            popup.stopLoading()
            popup.navigationDelegate = nil
            popup.uiDelegate = nil
            popupWebView = nil
        }
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
        webView.removeFromSuperview()
        return webView
    }

    func close() {
        guard !closed else { return }
        closed = true
        pollTask?.cancel()
        pollTask = nil
        if let popup = popupWebView {
            popup.stopLoading()
            popup.navigationDelegate = nil
            popup.uiDelegate = nil
            popupWebView = nil
        }
        guard !isDetached else { return }
        webView.stopLoading()
        webView.navigationDelegate = nil
        webView.uiDelegate = nil
    }

    // MARK: - Private loading & polling

    private func loadHome() {
        guard let url = Self.loginURL(storefront: storefront) else { return }
        isLoading = true
        statusText = "正在加载 Apple Music 网页端…"
        webView.load(URLRequest(url: url))
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self, !self.closed, self.captured == nil else { return }
                await self.probeForToken(manual: false)
            }
        }
    }

    private func probeForToken(manual: Bool) async {
        guard !closed, captured == nil else { return }

        let now = ProcessInfo.processInfo.systemUptime
        let state = await evaluateMusicKitState()
        if let sf = state?.storefront {
            lastKnownStorefront = sf
        }

        let mkToken: String? = state?.userToken.flatMap { raw -> String? in
            let normalized = AppleMusicAuth.normalizeUserToken(raw)
            guard normalized.count >= 40, !rejectedTokens.contains(normalized) else { return nil }
            return normalized
        }

        let cookies = await allCookies()
        let cookieToken = Self.extractMediaUserToken(from: cookies).flatMap {
            rejectedTokens.contains($0) ? nil : $0
        }

        let candidateToken = mkToken ?? cookieToken
        let isAuthorized = state?.authorized == true

        if isAuthorized && candidateToken != nil {
            if authorizedSince == nil {
                authorizedSince = now
            }
            cookieWithoutAuthSince = nil
            let elapsed = now - (authorizedSince ?? now)
            if Self.shouldFinishLogin(
                authorized: true,
                hasValidToken: true,
                authorizedDuration: elapsed,
                manualCheck: manual
            ) {
                let sf = state?.storefront ?? lastKnownStorefront ?? Self.storefrontFromURL(webView.url)
                deliverCaptured(token: candidateToken!, storefront: sf)
                return
            }
            statusText = "已检测到 Apple ID 登录成功，正在等待会话稳定…"
            return
        }

        authorizedSince = nil

        // Cookie exists (e.g. written by the Apple ID popup) but MusicKit JS on the main page
        // has not flipped `isAuthorized` yet: wait briefly, then reload once so MusicKit JS
        // hydrates the signed-in session before we hand the WebView off to the player.
        if cookieToken != nil && popupWebView == nil {
            if cookieWithoutAuthSince == nil {
                cookieWithoutAuthSince = now
            }
            let waitElapsed = now - (cookieWithoutAuthSince ?? now)
            statusText = "已检测到登录凭证，正在同步 Apple Music 网页授权状态…"
            if !didAutoReloadForAuth && (manual || waitElapsed >= Self.cookieAuthReloadDelay) {
                didAutoReloadForAuth = true
                cookieWithoutAuthSince = nil
                isLoading = true
                statusText = "正在刷新页面以完成 Apple Music 授权…"
                webView.reload()
                return
            }
        } else {
            cookieWithoutAuthSince = nil
        }

        if manual {
            statusText = "尚未检测到已授权的 Apple Music 会话，请在页面中点击「登录」完成 Apple ID 验证"
        }
    }

    private func deliverCaptured(token: String, storefront: String?) {
        guard !closed, captured == nil else { return }
        pollTask?.cancel()
        pollTask = nil
        statusText = "已确认 Apple Music 网页授权，正在验证账号状态…"
        captured = CapturedCredential(userToken: token, storefront: storefront)
    }

    private func evaluateMusicKitState() async -> MusicKitPollState? {
        guard let result = try? await webView.callAsyncJavaScript(Self.musicKitPollScript, arguments: [:], in: nil, contentWorld: .page),
              let jsonText = result as? String else {
            return nil
        }
        return Self.parseMusicKitPollJSON(jsonText)
    }

    private func allCookies() async -> [HTTPCookie] {
        await withCheckedContinuation { continuation in
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
                continuation.resume(returning: cookies)
            }
        }
    }

    // MARK: - WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView {
            isLoading = true
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if webView === self.webView {
            isLoading = false
            if let sf = Self.storefrontFromURL(webView.url) {
                lastKnownStorefront = sf
            }
            if captured == nil {
                statusText = "请在页面中登录 Apple ID，授权完成后将自动接入播放引擎"
            }
        }
        Task { await probeForToken(manual: false) }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error, isMain: webView === self.webView)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        handleNavigationError(error, isMain: webView === self.webView)
    }

    private func handleNavigationError(_ error: Error, isMain: Bool) {
        let nsError = error as NSError
        // Ignore routine cancellations and WebKit frame-load interruptions during auth redirects.
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
        if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
        if isMain {
            isLoading = false
            statusText = "页面加载遇到问题：\(error.localizedDescription)"
        }
    }

    func webView(_ webView: WKWebView,
                 decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else {
            decisionHandler(.allow)
            return
        }
        decisionHandler(Self.isAllowedNavigationURL(url) ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard !closed, captured == nil else { return }
        if webView === popupWebView {
            dismissPopup()
        } else if webView === self.webView {
            statusText = "网页进程已重启，正在重新加载…"
            reload()
        }
    }

    // MARK: - WKUIDelegate (preserve Apple ID sign-in popup window.opener)

    func webView(_ webView: WKWebView,
                 createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction,
                 windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard !closed else { return nil }
        if let url = navigationAction.request.url, !Self.isAllowedNavigationURL(url) {
            return nil
        }
        let popup = WKWebView(frame: webView.bounds, configuration: configuration)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        #if DEBUG
        if #available(macOS 13.3, iOS 16.4, *) {
            popup.isInspectable = true
        }
        #endif
        if let previous = popupWebView {
            previous.stopLoading()
            previous.navigationDelegate = nil
            previous.uiDelegate = nil
        }
        popupWebView = popup
        statusText = "请在弹出的 Apple ID 窗口完成登录与验证"
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if webView === popupWebView {
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            popupWebView = nil
            statusText = "验证窗口已关闭，正在等待 Apple Music 网页授权…"
            Task {
                // Give MusicKit JS a brief beat to process window.opener.postMessage.
                try? await Task.sleep(for: .milliseconds(500))
                await self.probeForToken(manual: false)
            }
        }
    }

    // MARK: - Pure helpers (unit-tested)

    /// Mirrors AM-Light's interactive login completion rule (`should_auto_switch_after_login`):
    /// requires `mk.isAuthorized === true` and a valid token to stay active for at least
    /// `authorizationSettleDelay` (1.5s) unless triggered explicitly via manual check.
    nonisolated static func shouldFinishLogin(
        authorized: Bool,
        hasValidToken: Bool,
        authorizedDuration: TimeInterval?,
        manualCheck: Bool
    ) -> Bool {
        guard authorized, hasValidToken else { return false }
        if manualCheck { return true }
        guard let authorizedDuration, authorizedDuration.isFinite else { return false }
        return authorizedDuration >= authorizationSettleDelay
    }

    nonisolated static func loginURL(storefront: String) -> URL? {
        let sf = AppleMusicAuth.normalizeStorefront(storefront) ?? "cn"
        return URL(string: "\(AppleMusicAuth.webOrigin)/\(sf)/home")
    }

    nonisolated static func isAllowedNavigationURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        // Block custom app schemes (music://, musics://, itms://) so iOS/macOS never
        // leaves the login sheet for the native Music app.
        return ["https", "http", "about", "blob", "data"].contains(scheme)
    }

    nonisolated static func storefrontFromURL(_ url: URL?) -> String? {
        guard let url, let host = url.host?.lowercased(),
              host == "music.apple.com" || host.hasSuffix(".music.apple.com") else { return nil }
        let segments = url.pathComponents.filter { $0 != "/" }
        return AppleMusicAuth.normalizeStorefront(segments.first)
    }

    nonisolated static func parseMusicKitPollJSON(_ text: String) -> MusicKitPollState? {
        guard let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let ready = (json["ready"] as? Bool) ?? false
        let authorized = (json["authorized"] as? Bool) ?? false
        let storefront = AppleMusicAuth.normalizeStorefront(json["storefront"] as? String)
        let rawToken = (json["userToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = rawToken.flatMap { $0.isEmpty ? nil : $0 }
        return MusicKitPollState(ready: ready, authorized: authorized, storefront: storefront, userToken: token)
    }

    nonisolated static func extractMediaUserToken(from cookies: [HTTPCookie]) -> String? {
        for cookie in cookies {
            guard cookie.name.caseInsensitiveCompare("media-user-token") == .orderedSame else { continue }
            let domain = cookie.domain.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
            guard domain == "music.apple.com" || domain.hasSuffix(".music.apple.com") else { continue }
            let normalized = AppleMusicAuth.normalizeUserToken(cookie.value)
            if normalized.count >= 40 {
                return normalized
            }
        }
        return nil
    }

    private static let musicKitPollScript = #"""
    try {
        const mk = window.MusicKit && window.MusicKit.getInstance ? window.MusicKit.getInstance() : null;
        if (!mk) return JSON.stringify({ ready: false });
        return JSON.stringify({
            ready: true,
            authorized: !!mk.isAuthorized,
            storefront: String(mk.storefrontId || ""),
            userToken: String(mk.musicUserToken || "")
        });
    } catch (e) {
        return JSON.stringify({ ready: false });
    }
    """#
}
