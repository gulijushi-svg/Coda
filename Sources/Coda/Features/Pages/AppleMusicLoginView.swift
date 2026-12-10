import SwiftUI
import WebKit
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

/// Apple Music sign-in panel hosted inside `LoginSheet` and first-launch onboarding.
/// Uses a persistent `WKWebView` to sign in on `music.apple.com` (ported from AM-Light's
/// `web_am_player.rs`), waits until `MusicKit.getInstance().isAuthorized` settles, and hands
/// the live authenticated `WKWebView` directly to `AppleMusicWebPlayer` for full-length playback.
struct AppleMusicLoginPanel: View {
    /// Kept for call-site compatibility; Apple Music sign-in always activates and updates the live session.
    var addsAccount = false
    /// Reported to the parent sheet so it stays open while credentials are verified and saved.
    @Binding var isBusy: Bool
    /// Called once the account is saved; nil dismisses the presenting sheet.
    var onDone: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var storefront: AppleMusicStorefront = .defaultForCurrentLocale()
    @State private var webSession: AppleMusicWebLoginSession?
    @State private var showWebLogin = false
    @State private var isVerifying = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var webErrorMessage: String?
    @State private var verificationTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: Theme.Spacing.control) {
            Text("在 Apple Music 官方网页完成 Apple ID 登录，授权后将直接通过网页 MusicKit 播放完整歌曲")
                .font(Theme.Typography.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Theme.Spacing.small)

            HStack {
                Text("登录入口地区")
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Picker("登录入口地区", selection: $storefront) {
                    ForEach(AppleMusicStorefront.allCases) { region in
                        Text(region.displayName).tag(region)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .disabled(isVerifying)
            }
            .padding(.horizontal, Theme.Spacing.component)

            Button {
                openWebLogin()
            } label: {
                Label("网页登录 Apple Music", systemImage: "globe")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(Theme.accent)
            .controlSize(.large)
            .disabled(isVerifying)
            .padding(.horizontal, Theme.Spacing.component)

            if isVerifying {
                HStack(spacing: Theme.Spacing.small) {
                    ProgressView()
                        .controlSize(.small)
                    Text(statusMessage ?? "正在验证 Apple Music 登录状态…")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, Theme.Spacing.tight)
            } else if let statusMessage {
                Text(statusMessage)
                    .font(Theme.Typography.caption)
                    .foregroundStyle(statusIsError ? Theme.accent : .secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, Theme.Spacing.component)
            }
        }
        .appleMusicOnChange(of: isVerifying) { verifying in
            isBusy = verifying
        }
        .onDisappear {
            verificationTask?.cancel()
            verificationTask = nil
            closeWebLogin()
        }
        .sheet(isPresented: $showWebLogin, onDismiss: {
            closeWebLogin()
        }) {
            if let session = webSession {
                AppleMusicWebLoginSheet(
                    session: session,
                    isVerifying: isVerifying,
                    verificationError: webErrorMessage,
                    onCaptured: { captured in
                        handleCapturedWebCredential(captured)
                    },
                    onCancel: {
                        showWebLogin = false
                        closeWebLogin()
                    }
                )
            }
        }
    }

    private func openWebLogin() {
        statusMessage = nil
        statusIsError = false
        webErrorMessage = nil
        webSession?.close()
        // Close any previous hidden playback WebView (preserving cookies) before opening the
        // interactive login WebView in the same persistent data store.
        AppleMusicWebPlayer.shared.teardownForInteractiveLogin()
        let session = AppleMusicWebLoginSession(storefront: storefront.rawValue)
        webSession = session
        showWebLogin = true
        session.start()
    }

    private func closeWebLogin() {
        webSession?.close()
        webSession = nil
        webErrorMessage = nil
    }

    private func handleCapturedWebCredential(_ captured: AppleMusicWebLoginSession.CapturedCredential) {
        guard !isVerifying else { return }
        webErrorMessage = nil
        verifyAndSave(rawToken: captured.userToken, storefrontHint: captured.storefront ?? storefront.rawValue)
    }

    private func verifyAndSave(rawToken: String, storefrontHint: String?) {
        verificationTask?.cancel()
        isVerifying = true
        statusIsError = false
        statusMessage = "正在验证 Apple Music 账号状态…"
        verificationTask = Task {
            defer { isVerifying = false }
            do {
                let authenticated = try await AppleMusicAuth.shared.authenticate(
                    rawToken: rawToken,
                    storefrontHint: storefrontHint
                )
                try Task.checkCancellation()
                statusMessage = "正在保存并启用 Apple Music…"

                // Always activate Apple Music so `AppleMusicAuth.shared` and the active
                // account immediately reflect the freshly signed-in session.
                try await MusicAccountManager.shared.saveAndActivate(
                    provider: .appleMusic,
                    credentials: authenticated.credentials,
                    nickname: authenticated.nickname
                )

                // Promote Apple Music to the front of platform order when no other platform
                // has a signed-in account, so merged search and playback prefer Apple Music.
                let hasOtherSignedIn = MusicAccountManager.shared.accounts.contains { $0.provider != .appleMusic }
                if !hasOtherSignedIn && AggregateMode.shared.order.first != .appleMusic {
                    let reordered = [.appleMusic] + AggregateMode.shared.order.filter { $0 != .appleMusic }
                    AggregateMode.shared.setOrder(reordered)
                }

                let verifiedStorefront = authenticated.credentials["storefront"]
                    ?? authenticated.result.detectedStorefront
                    ?? storefrontHint
                    ?? storefront.rawValue
                let verifiedToken = authenticated.credentials["media_user_token"] ?? rawToken

                // Hand the live, already-authorized WKWebView straight to AppleMusicWebPlayer
                // BEFORE dismissing the sheet so FairPlay DRM & MusicKit JS stay warm with zero reload.
                let adoptedWebView = webSession?.detachAuthenticatedWebView()
                showWebLogin = false
                webSession = nil
                webErrorMessage = nil

                if let adoptedWebView {
                    AppleMusicWebPlayer.shared.adoptAuthenticatedWebView(
                        adoptedWebView,
                        token: verifiedToken,
                        storefront: verifiedStorefront
                    )
                } else {
                    AppleMusicWebPlayer.shared.warmUpIfSignedIn()
                }

                ToastCenter.shared.show(authenticated.result.message)
                done()
            } catch is CancellationError {
                return
            } catch {
                let message = error.localizedDescription
                statusIsError = true
                statusMessage = message
                webErrorMessage = message
                let normalized = AppleMusicAuth.normalizeUserToken(rawToken)
                webSession?.resumeAfterVerificationFailure(rejectedToken: normalized)
            }
        }
    }

    private func done() {
        if let onDone { onDone() } else { dismiss() }
    }
}

/// Interactive `WKWebView` sheet for signing in to `https://music.apple.com` and handing the
/// authenticated WebView straight to `AppleMusicWebPlayer` across macOS and iOS/iPadOS.
struct AppleMusicWebLoginSheet: View {
    @ObservedObject var session: AppleMusicWebLoginSession
    let isVerifying: Bool
    let verificationError: String?
    let onCaptured: (AppleMusicWebLoginSession.CapturedCredential) -> Void
    let onCancel: () -> Void

    var body: some View {
        #if os(macOS)
        VStack(spacing: 0) {
            HStack(spacing: Theme.Spacing.control) {
                Text("Apple Music 网页登录")
                    .font(Theme.Typography.cardTitle)
                if session.isLoading || isVerifying {
                    ProgressView()
                        .controlSize(.small)
                }
                Spacer()
                Button("刷新") { session.reload() }
                    .disabled(isVerifying)
                Button("检查登录") { session.checkNow() }
                    .disabled(isVerifying)
                Button("取消", action: onCancel)
                    .disabled(isVerifying)
            }
            .padding(.horizontal, Theme.Spacing.component)
            .padding(.vertical, Theme.Spacing.control)

            Divider()
            browserContent
            Divider()
            statusBar
        }
        .frame(minWidth: 820, minHeight: 640)
        .interactiveDismissDisabled(isVerifying)
        .appleMusicOnChange(of: session.captured) { captured in
            if let captured { onCaptured(captured) }
        }
        #else
        NavigationStack {
            VStack(spacing: 0) {
                browserContent
                Divider()
                statusBar
            }
            .navigationTitle("Apple Music 登录")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                        .disabled(isVerifying)
                }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        session.reload()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("刷新")
                    .disabled(isVerifying)

                    Button("检查登录") {
                        session.checkNow()
                    }
                    .disabled(isVerifying)
                }
            }
        }
        .interactiveDismissDisabled(isVerifying)
        .appleMusicOnChange(of: session.captured) { captured in
            if let captured { onCaptured(captured) }
        }
        #endif
    }

    private var browserContent: some View {
        ZStack {
            AppleMusicWebViewRepresentable(webView: session.webView, isDetached: session.isDetached)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let popup = session.popupWebView {
                VStack(spacing: 0) {
                    HStack {
                        Text("Apple ID 验证")
                            .font(Theme.Typography.caption.weight(.semibold))
                        Spacer()
                        Button("关闭验证窗口") { session.dismissPopup() }
                            .font(Theme.Typography.caption)
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.accent)
                    }
                    .padding(.horizontal, Theme.Spacing.control)
                    .padding(.vertical, Theme.Spacing.small)
                    .background(.regularMaterial)

                    Divider()

                    AppleMusicWebViewRepresentable(webView: popup, isDetached: false)
                        .id(ObjectIdentifier(popup))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Platform.windowBackgroundColor)
            }

            if isVerifying {
                VStack(spacing: Theme.Spacing.control) {
                    ProgressView()
                    Text("正在验证 Apple Music 账号状态…")
                        .font(Theme.Typography.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(Theme.Spacing.component)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: Theme.Radius.large, style: .continuous))
            }
        }
    }

    private var statusBar: some View {
        HStack(spacing: Theme.Spacing.small) {
            if session.isLoading && !isVerifying {
                ProgressView()
                    .controlSize(.small)
            }
            Text(verificationError ?? session.statusText)
                .font(Theme.Typography.caption)
                .foregroundStyle(verificationError != nil ? Theme.accent : .secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.vertical, Theme.Spacing.small)
    }
}

private extension View {
    @ViewBuilder
    func appleMusicOnChange<V: Equatable>(of value: V, perform action: @escaping (V) -> Void) -> some View {
        #if os(macOS)
        onChange(of: value) { _, newValue in action(newValue) }
        #else
        if #available(iOS 17, *) {
            onChange(of: value) { _, newValue in action(newValue) }
        } else {
            onChange(of: value, perform: action)
        }
        #endif
    }
}

/// Hosts a `WKWebView` inside a neutral container view so `detachAuthenticatedWebView()` can
/// cleanly reparent the live `WKWebView` to `AppleMusicWebPlayer` before SwiftUI tears down
/// the sheet, preventing sheet dismissal from ever disturbing the adopted player WebView.
#if os(macOS)
private struct AppleMusicWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    let isDetached: Bool

    func makeNSView(context: Context) -> NSView {
        let container = NSView(frame: .zero)
        attachIfNeeded(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        attachIfNeeded(to: container)
    }

    private func attachIfNeeded(to container: NSView) {
        guard !isDetached else { return }
        if webView.superview !== container {
            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.width, .height]
            container.addSubview(webView)
        }
    }
}
#else
private struct AppleMusicWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    let isDetached: Bool

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        attachIfNeeded(to: container)
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        attachIfNeeded(to: container)
    }

    private func attachIfNeeded(to container: UIView) {
        guard !isDetached else { return }
        if webView.superview !== container {
            webView.removeFromSuperview()
            webView.frame = container.bounds
            webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(webView)
        }
    }
}
#endif
