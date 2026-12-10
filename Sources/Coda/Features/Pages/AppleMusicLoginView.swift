import SwiftUI
import WebKit

/// Apple Music sign-in panel hosted inside `PlatformLoginPanel` (both Settings login sheet
/// and first-launch onboarding). Primary flow uses an isolated `WKWebView` to sign in on
/// `music.apple.com` and capture `Media-User-Token` automatically; manual Token / Cookie
/// paste is provided as a fallback.
struct AppleMusicLoginPanel: View {
    /// Adds the signed-in account to the saved list instead of switching to it.
    var addsAccount = false
    /// Reported to the parent sheet so it stays open while credentials are verified and saved.
    @Binding var isBusy: Bool
    /// Called once the account is saved; nil dismisses the presenting sheet.
    var onDone: (() -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var storefront: AppleMusicStorefront = .defaultForCurrentLocale()
    @State private var webSession: AppleMusicWebLoginSession?
    @State private var showWebLogin = false
    @State private var showManualInput = false
    @State private var manualTokenInput = ""
    @State private var isVerifying = false
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var webErrorMessage: String?
    @State private var verificationTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: Theme.Spacing.control) {
            Text("在 Apple Music 官方网页登录 Apple ID，将自动获取 Media-User-Token 并保存在本机钥匙串")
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

            Divider()
                .padding(.horizontal, Theme.Spacing.component)

            VStack(spacing: Theme.Spacing.small) {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showManualInput.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("手动粘贴 Media-User-Token / Cookie")
                        Image(systemName: showManualInput ? "chevron.up" : "chevron.down")
                            .font(.caption2)
                    }
                    .font(Theme.Typography.caption)
                    .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .disabled(isVerifying)

                if showManualInput {
                    VStack(spacing: Theme.Spacing.small) {
                        TextField("粘贴 media-user-token 或完整 Cookie 字符串", text: $manualTokenInput)
                            .textFieldStyle(.roundedBorder)
                            .font(Theme.Typography.caption)
                            #if os(iOS)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            #endif
                            .disabled(isVerifying)

                        HStack(spacing: Theme.Spacing.small) {
                            Button("从剪贴板粘贴") {
                                if let text = Platform.pasteboardString, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    manualTokenInput = text
                                    statusMessage = nil
                                    statusIsError = false
                                } else {
                                    statusIsError = true
                                    statusMessage = "剪贴板为空，请先复制 media-user-token 或 Cookie"
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isVerifying)

                            Spacer()

                            Button("验证并登录") {
                                submitManualToken()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Theme.accent)
                            .controlSize(.small)
                            .disabled(isVerifying || manualTokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    }
                    .padding(.horizontal, Theme.Spacing.component)
                }
            }

            if isVerifying {
                HStack(spacing: Theme.Spacing.small) {
                    ProgressView()
                        .controlSize(.small)
                    Text(statusMessage ?? "正在验证 Apple Music 凭证…")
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
        if !addsAccount {
            AppleMusicWebPlayer.shared.teardownForInteractiveLogin()
        }
        let session = AppleMusicWebLoginSession(
            storefront: storefront.rawValue,
            usesPersistentStore: !addsAccount
        )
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
        verifyAndSave(rawToken: captured.userToken, storefrontHint: captured.storefront ?? storefront.rawValue, fromWebLogin: true)
    }

    private func submitManualToken() {
        let raw = manualTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        verifyAndSave(rawToken: raw, storefrontHint: storefront.rawValue, fromWebLogin: false)
    }

    private func verifyAndSave(rawToken: String, storefrontHint: String?, fromWebLogin: Bool) {
        verificationTask?.cancel()
        isVerifying = true
        statusIsError = false
        statusMessage = "正在验证 Apple Music 凭证…"
        verificationTask = Task {
            defer { isVerifying = false }
            do {
                let authenticated = try await AppleMusicAuth.shared.authenticate(
                    rawToken: rawToken,
                    storefrontHint: storefrontHint
                )
                try Task.checkCancellation()
                statusMessage = "正在保存账号信息…"
                if addsAccount {
                    let item = try await MusicAccountManager.shared.addAccount(
                        provider: .appleMusic,
                        credentials: authenticated.credentials,
                        nickname: authenticated.nickname
                    )
                    ToastCenter.shared.show(MusicAccountManager.shared.addedMessage(for: item))
                } else {
                    try await MusicAccountManager.shared.saveAndActivate(
                        provider: .appleMusic,
                        credentials: authenticated.credentials,
                        nickname: authenticated.nickname
                    )
                    ToastCenter.shared.show(authenticated.result.message)
                }
                showWebLogin = false
                closeWebLogin()
                if !addsAccount {
                    AppleMusicWebPlayer.shared.warmUpIfSignedIn()
                }
                done()
            } catch is CancellationError {
                return
            } catch {
                let message = error.localizedDescription
                statusIsError = true
                statusMessage = message
                if fromWebLogin {
                    webErrorMessage = message
                    let normalized = AppleMusicAuth.normalizeUserToken(rawToken)
                    webSession?.resumeAfterVerificationFailure(rejectedToken: normalized)
                }
            }
        }
    }

    private func done() {
        if let onDone { onDone() } else { dismiss() }
    }
}

/// Interactive `WKWebView` sheet for signing in to `https://music.apple.com` and capturing
/// `Media-User-Token` automatically across macOS and iOS/iPadOS.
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
            AppleMusicWebViewRepresentable(webView: session.webView)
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

                    AppleMusicWebViewRepresentable(webView: popup)
                        .id(ObjectIdentifier(popup))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .background(Platform.windowBackgroundColor)
            }

            if isVerifying {
                VStack(spacing: Theme.Spacing.control) {
                    ProgressView()
                    Text("正在验证 Apple Music 凭证…")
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

#if os(macOS)
private struct AppleMusicWebViewRepresentable: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}
#else
private struct AppleMusicWebViewRepresentable: UIViewRepresentable {
    let webView: WKWebView
    func makeUIView(context: Context) -> WKWebView { webView }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}
#endif
