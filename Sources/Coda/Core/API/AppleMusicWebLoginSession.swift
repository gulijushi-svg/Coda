// Native WKWebView interactive login session for Apple Music (`music.apple.com`),
// porting AM-Light's MusicKit JS token capture (`src/web_am_player.rs`) to macOS and iOS
// without spawning an external Chromium/Edge browser.
import Combine
import Foundation
import WebKit

/// One isolated WebKit session for interactive Apple ID sign-in on `music.apple.com`.
/// Uses a non-persistent cookie store so accounts stay isolated and no session residue
/// remains on disk after sign-in completes or is cancelled.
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

    let webView: WKWebView
    @Published private(set) var popupWebView: WKWebView?
    @Published private(set) var isLoading = true
    @Published private(set) var statusText = "正在加载 Apple Music 网页端…"
    @Published private(set) var captured: CapturedCredential?

    private let storefront: String
    private var pollTask: Task<Void, Never>?
    private var rejectedTokens: Set<String> = []
    private var closed = false
    private var lastKnownStorefront: String?

    init(storefront: String = "cn") {
        let sf = AppleMusicAuth.normalizeStorefront(storefront) ?? "cn"
        self.storefront = sf
        self.lastKnownStorefront = sf

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        #if os(iOS)
        configuration.defaultWebpagePreferences.preferredContentMode = .desktop
        configuration.allowsInlineMediaPlayback = true
        #endif

        self.webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 820, height: 640), configuration: configuration)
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
        guard !closed else { return }
        if let rejectedToken, !rejectedToken.isEmpty {
            rejectedTokens.insert(rejectedToken)
        }
        captured = nil
        statusText = "请在网页中重新完成 Apple ID 登录"
        startPolling()
    }

    /// Manually checks both `window.MusicKit.getInstance()` and the isolated cookie store.
    func checkNow() {
        guard !closed else { return }
        statusText = "正在检测登录状态…"
        Task { await probeForToken(manual: true) }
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
                try? await Task.sleep(for: .milliseconds(1_200))
                guard !Task.isCancelled, let self, !self.closed, self.captured == nil else { return }
                await self.probeForToken(manual: false)
            }
        }
    }

    private func probeForToken(manual: Bool) async {
        guard !closed, captured == nil else { return }

        // 1. Primary path (same as AM-Light): read window.MusicKit.getInstance()
        if let state = await evaluateMusicKitState() {
            if let sf = state.storefront {
                lastKnownStorefront = sf
            }
            if let rawToken = state.userToken {
                let normalized = AppleMusicAuth.normalizeUserToken(rawToken)
                let accepted = !normalized.isEmpty
                    && normalized.count >= 40
                    && !rejectedTokens.contains(normalized)
                    && (state.authorized || AppleMusicAuth.looksLikeMediaUserToken(normalized))
                if accepted {
                    deliverCaptured(token: normalized, storefront: state.storefront ?? lastKnownStorefront)
                    return
                }
            }
        }

        // 2. Fallback path: read isolated WKHTTPCookieStore (`media-user-token` may be HttpOnly)
        let cookies = await allCookies()
        if let cookieToken = Self.extractMediaUserToken(from: cookies),
           !rejectedTokens.contains(cookieToken) {
            let urlSF = Self.storefrontFromURL(webView.url)
            deliverCaptured(token: cookieToken, storefront: lastKnownStorefront ?? urlSF)
            return
        }

        if manual {
            statusText = "尚未检测到已登录的 Apple Music 会话，请在页面中点击「登录」完成 Apple ID 验证"
        }
    }

    private func deliverCaptured(token: String, storefront: String?) {
        guard !closed, captured == nil else { return }
        pollTask?.cancel()
        pollTask = nil
        statusText = "已获取登录凭证，正在验证账号状态…"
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
                statusText = "请在页面中登录 Apple ID，登录完成后将自动捕获凭证"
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
            statusText = "验证窗口已关闭，正在读取登录状态…"
            Task {
                // Give MusicKit JS a brief beat to process window.opener.postMessage.
                try? await Task.sleep(for: .milliseconds(350))
                await self.probeForToken(manual: false)
            }
        }
    }

    // MARK: - Pure helpers (unit-tested)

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
