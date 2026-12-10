import Combine
import Foundation

struct MusicAccount: Codable, Identifiable {
    let id: String
    let provider: MusicProvider
    let userID: String
    var nickname: String
    var credentials: [String: String]
    var membership: MusicMembershipSnapshot? = nil
    var avatarURL: String? = nil
}

enum MusicAccountValidity: String {
    case checking = "验证中…"
    case valid = "有效"
    case invalid = "失效"
    case unknown = "暂无法验证"
}

@MainActor
final class MusicAccountManager: ObservableObject {
    static let shared = MusicAccountManager()
    @Published private(set) var accounts: [MusicAccount] = []
    @Published private(set) var isSwitching = false
    @Published private(set) var refreshingMembershipIDs: Set<String> = []
    @Published private(set) var failedMembershipIDs: Set<String> = []
    @Published private var validityResults: [String: (credentials: [String: String], status: MusicAccountValidity)] = [:]
    /// Checks in flight, keyed by account. `.checking` is reported only while
    /// one runs: a stored `.checking` marker left by a cancelled check kept the
    /// sidebar badge's 30 Hz pulse (and a window layout per frame) running forever.
    @Published private var validityChecks: [String: UUID] = [:]

    func validity(for item: MusicAccount) -> MusicAccountValidity {
        if let result = validityResults[item.id], result.credentials == item.credentials { return result.status }
        return validityChecks[item.id] == nil ? .unknown : .checking
    }

    private func checkValidity(_ item: MusicAccount) async {
        let check = UUID()
        validityChecks[item.id] = check
        defer { if validityChecks[item.id] == check { validityChecks[item.id] = nil } }
        let status: MusicAccountValidity
        do {
            switch item.provider {
            case .netease:
                let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
                client.setCookies(item.credentials)
                let data = try await client.eapi("/nuser/account/get")
                let response = try client.decoded(NeteaseAPI.AccountResponse.self, from: data)
                if response.code == 200 {
                    status = response.profile.map { String($0.userId) == item.userID ? .valid : .invalid } ?? .invalid
                } else { status = .unknown }
            case .qq:
                let auth = QQMusicAuth(persistsSession: false)
                auth.importCookies(item.credentials, nickname: item.nickname)
                status = await QQMusicAPI.shared.sessionValidity(credential: auth.collectionCredential)
            case .qishui:
                let profile = try await QishuiMusicAPI.shared.profile(credentials: item.credentials)
                status = QishuiMusicAPI.string(profile["id"]) == item.userID ? .valid : .invalid
            case .kugou:
                status = try await KugouMusicAPI.shared.loginValidity(credentials: item.credentials)
            case .bodian:
                status = item.credentials["userid"] == item.userID
                    ? try await BodianMusicAPI.shared.validity(credentials: item.credentials) : .invalid
            case .appleMusic:
                status = item.credentials["userid"] == item.userID
                    ? await AppleMusicAuth.shared.validity(credentials: item.credentials) : .invalid
            }
        } catch QishuiError.expiredLogin { status = .invalid }
        catch AppleMusicError.authRequired { status = .invalid }
        catch NeteaseAPIError.needLogin { status = .invalid }
        catch is CancellationError { return }
        catch let error as URLError where error.code == .cancelled { return }
        catch { status = .unknown }
        // A finished answer stays valid for these credentials even if the
        // caller was cancelled meanwhile; only a changed account discards it.
        guard accounts.contains(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
        validityResults[item.id] = (item.credentials, status)
    }

    private let key = "music.savedAccounts.v1"
    private init() {
        if let data = ProviderCredentialDefaults.shared.data(forKey: key), let saved = try? JSONDecoder().decode([MusicAccount].self, from: data) { accounts = saved }
    }
    var currentID: String? {
        let account = AccountStore.shared
        guard account.isLoggedIn else { return nil }
        let uid: String
        switch account.provider {
        case .netease: uid = String(account.profile?.userId ?? 0)
        case .qq: uid = QQMusicAuth.shared.uin
        case .qishui: uid = QishuiMusicAPI.shared.userID
        case .bodian: uid = BodianMusicAPI.shared.userID
        case .kugou: uid = KugouMusicAuth.shared.userId
        case .appleMusic: uid = AppleMusicAuth.shared.userID
        }
        return "\(account.provider.rawValue):\(uid)"
    }
    func rememberCurrent() throws {
        let account = AccountStore.shared
        guard let id = currentID, let profile = account.profile else { return }
        let credentials: [String: String]
        switch account.provider {
        case .netease: credentials = NeteaseClient.shared.authenticationCookies()
        case .qq: credentials = QQMusicAuth.shared.exportedCredentials
        case .qishui: credentials = QishuiMusicAPI.shared.credentials
        case .bodian: credentials = BodianMusicAPI.shared.credentials
        case .kugou: credentials = KugouMusicAuth.shared.exportedCredentials
        case .appleMusic: credentials = AppleMusicAuth.shared.credentials
        }
        var item = MusicAccount(id: id, provider: account.provider, userID: String(id.dropFirst(account.provider.rawValue.count + 1)), nickname: profile.nickname, credentials: credentials)
        let existing = accounts.first { $0.id == id }
        item.membership = existing?.membership
        item.avatarURL = profile.avatarUrl.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.avatarURL
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
    }
    struct LoginTransfer: Codable {
        let format: String
        let version: Int
        let accounts: [MusicAccount]
    }

    private enum TransferError: LocalizedError {
        case empty, invalid
        var errorDescription: String? {
            switch self {
            case .empty: return "没有可导出的登录数据，请先登录账号。"
            case .invalid: return "剪贴板中没有有效的 Coda 登录数据，或数据版本不受支持。"
            }
        }
    }

    func exportLoginData() throws -> String {
        try rememberCurrent()
        guard !accounts.isEmpty else { throw TransferError.empty }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(LoginTransfer(format: "coda-login", version: 1, accounts: accounts))
        return String(decoding: data, as: UTF8.self)
    }

    /// Product/version validation happens before accessing or writing credentials.
    static func decodeLoginTransfer(_ text: String) throws -> LoginTransfer {
        guard text.utf8.count <= 5_000_000,
              let transfer = try? JSONDecoder().decode(LoginTransfer.self, from: Data(text.utf8)),
              transfer.format == "coda-login", transfer.version == 1,
              !transfer.accounts.isEmpty, transfer.accounts.count <= 100 else { throw TransferError.invalid }
        return transfer
    }

    /// Validate the entire payload before writing; importing never replaces the active session.
    func importLoginData(_ text: String) throws -> Int {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        let transfer = try Self.decodeLoginTransfer(text)
        var seen = Set<String>()
        for item in transfer.accounts {
            guard !item.userID.isEmpty, item.userID != "0",
                  item.id == "\(item.provider.rawValue):\(item.userID)",
                  seen.insert(item.id).inserted else { throw TransferError.invalid }
            switch item.provider {
            case .netease:
                guard Int(item.userID).map({ $0 > 0 }) == true,
                      item.credentials["MUSIC_U"]?.isEmpty == false else { throw TransferError.invalid }
            case .qq:
                let candidate = QQMusicAuth(persistsSession: false)
                candidate.importCookies(item.credentials, nickname: item.nickname)
                guard candidate.uin == item.userID, !item.credentials.isEmpty else { throw TransferError.invalid }
            case .qishui:
                guard item.credentials["userid"] == item.userID, QishuiMusicAPI.validSessionID(item.credentials["sessionid"] ?? "") else { throw TransferError.invalid }
            case .bodian:
                guard item.credentials["userid"] == item.userID, BodianMusicAPI.validSession(item.credentials) else { throw TransferError.invalid }
            case .kugou:
                let uid = (item.credentials["userid"] ?? item.credentials["user_id"] ?? "").filter(\.isNumber)
                guard uid == item.userID, item.credentials["token"]?.isEmpty == false else { throw TransferError.invalid }
            case .appleMusic:
                guard item.credentials["userid"] == item.userID, AppleMusicAuth.validSession(item.credentials) else { throw TransferError.invalid }
            }
        }
        // Capture current credentials in the same write so a storage failure is atomic.
        let activeID = currentID
        let imported = transfer.accounts.filter { $0.id != activeID }
        let importedIDs = Set(imported.map(\.id))
        try persist(accounts.filter { !importedIDs.contains($0.id) } + imported)
        return imported.count
    }

    private func persist(_ next: [MusicAccount]) throws {
        let data = try JSONEncoder().encode(next)
        guard ProviderCredentialDefaults.shared.set(data, forKey: key) else { throw MusicProviderError.storage(ProviderCredentialDefaults.shared.lastError ?? -1) }
        accounts = next
    }

    func refreshMemberships() async {
        for item in accounts {
            guard !Task.isCancelled else { return }
            await refreshStatus(of: item)
        }
    }

    /// Refreshes one saved account's login validity and membership.
    func refreshStatus(of item: MusicAccount) async {
        guard refreshingMembershipIDs.insert(item.id).inserted else { return }
        defer { refreshingMembershipIDs.remove(item.id) }
        await checkValidity(item)
        guard !Task.isCancelled else { return }
        do {
            let membership: MusicMembership
            switch item.provider {
            case .netease:
                let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
                client.setCookies(item.credentials)
                let data = try await client.eapi("/music-vip-membership/client/vip/info", ["userId": item.userID])
                let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
                membership = MusicMembership.netease(json)
            case .qq:
                let auth = QQMusicAuth(persistsSession: false)
                auth.importCookies(item.credentials, nickname: item.nickname)
                membership = try await auth.membershipStatus()
                // Accounts added before the profile was read on login still show the placeholder name.
                if item.avatarURL == nil || QQMusicAuth.isPlaceholderNickname(item.nickname) {
                    await updateProfile(of: item, from: Self.qqProfile(auth))
                }
            case .qishui:
                membership = try await QishuiMusicAPI.shared.membership(credentials: item.credentials)
            case .kugou:
                membership = try await KugouMusicAPI.shared.membershipStatus(credentials: item.credentials)
            case .bodian:
                membership = try await BodianMusicAPI.shared.membership(credentials: item.credentials)
            case .appleMusic:
                membership = try await AppleMusicAuth.shared.membership(credentials: item.credentials)
            }
            guard !Task.isCancelled,
                  let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
            guard membership != .unknown else { failedMembershipIDs.insert(item.id); return }
            var next = accounts
            next[index].membership = .init(membership: membership, checkedAt: Date())
            try persist(next)
            failedMembershipIDs.remove(item.id)
        } catch is CancellationError { return }
        catch {
            guard !Task.isCancelled else { return }
            if accounts.contains(where: { $0.id == item.id && $0.credentials == item.credentials }) {
                failedMembershipIDs.insert(item.id)
            }
        }
    }

    /// Nickname and avatar of a QQ login, read with that login's own credentials.
    private static func qqProfile(_ auth: QQMusicAuth) async -> (nickname: String?, avatar: String?) {
        await auth.fetchProfile()
        let nick = auth.nickname
        let logo = auth.exportedCredentials["logo"]
        return (QQMusicAuth.isPlaceholderNickname(nick) ? nil : nick, logo?.isEmpty == false ? logo : nil)
    }

    private func updateProfile(of item: MusicAccount, from profile: (nickname: String?, avatar: String?)) async {
        guard let index = accounts.firstIndex(where: { $0.id == item.id && $0.credentials == item.credentials }) else { return }
        var next = accounts
        var changed = false
        if let nick = profile.nickname, nick != next[index].nickname { next[index].nickname = nick; changed = true }
        if let avatar = profile.avatar, avatar != next[index].avatarURL { next[index].avatarURL = avatar; changed = true }
        if changed { try? persist(next) }
    }

    /// Membership line shown under an account in settings and the sidebar.
    func membershipTitle(for item: MusicAccount) -> String {
        if refreshingMembershipIDs.contains(item.id), item.membership == nil { return "查询中…" }
        let title = item.membership?.membership.rawValue ?? MusicMembership.unknown.rawValue
        return failedMembershipIDs.contains(item.id) && item.membership != nil ? title + "（待更新）" : title
    }
    /// Makes a saved account the base one: the account behind single-account pages.
    /// Songs of every platform stay playable, so the queue is left alone.
    func makeBase(_ item: MusicAccount) async throws {
        guard !isSwitching, item.id != currentID else { return }
        try rememberCurrent()
        isSwitching = true
        defer { isSwitching = false }
        // Persist before replacing a session; keychain failure leaves the current login intact.
        try useSession(of: item)
        await activate(item.provider)
    }

    /// Puts an account's session in use on its platform, keeping the replaced one switchable.
    func useSession(of item: MusicAccount) throws {
        // A session in use may be newer than the saved copy.
        guard liveUserID(of: item.provider) != item.userID else { return }
        syncLiveSession(of: item.provider)
        try restoreSession(of: item)
    }

    private func restoreSession(of item: MusicAccount) throws {
        switch item.provider {
        case .netease: try NeteaseClient.shared.replaceAuthentication(with: item.credentials)
        case .qq: QQMusicAuth.shared.importCookies(item.credentials, nickname: item.nickname)
        case .qishui: try QishuiMusicAPI.shared.restore(item.credentials)
        case .bodian: try BodianMusicAPI.shared.restore(item.credentials)
        case .kugou: KugouMusicAuth.shared.restore(item.credentials)
        case .appleMusic: try AppleMusicAuth.shared.restore(item.credentials)
        }
    }

    /// The account each platform's own session belongs to, whether or not it is active.
    func liveUserID(of provider: MusicProvider) -> String? {
        guard AccountStore.hasSession(provider) else { return nil }
        let userID: String
        switch provider {
        case .netease:
            // NetEase sessions carry no user ID; the saved account with this token is the owner.
            let token = NeteaseClient.shared.authenticationCookies()["MUSIC_U"]
            userID = accounts.first { $0.provider == .netease && $0.credentials["MUSIC_U"] == token }?.userID ?? ""
        case .qq: userID = QQMusicAuth.shared.uin
        case .qishui: userID = QishuiMusicAPI.shared.userID
        case .bodian: userID = BodianMusicAPI.shared.userID
        case .kugou: userID = KugouMusicAuth.shared.userId
        case .appleMusic: userID = AppleMusicAuth.shared.userID
        }
        return userID.isEmpty ? nil : userID
    }

    /// Aggregation uses every saved platform, so each needs a live session.
    func restoreInactiveSessions() {
        for provider in MusicProvider.allCases where provider != AccountStore.shared.provider {
            let saved = accounts.filter { $0.provider == provider }
            guard let last = saved.last else { continue }
            if let live = liveUserID(of: provider), saved.contains(where: { $0.userID == live }) { continue }
            try? restoreSession(of: last)
        }
    }

    /// Keeps a renewed session in the saved list while its platform is not active.
    func syncLiveSession(of provider: MusicProvider) {
        guard let live = liveUserID(of: provider),
              let index = accounts.firstIndex(where: { $0.provider == provider && $0.userID == live }) else { return }
        let credentials: [String: String]
        switch provider {
        case .netease: credentials = NeteaseClient.shared.authenticationCookies()
        case .qq: credentials = QQMusicAuth.shared.exportedCredentials
        case .qishui: credentials = QishuiMusicAPI.shared.credentials
        case .bodian: credentials = BodianMusicAPI.shared.credentials
        case .kugou: credentials = KugouMusicAuth.shared.exportedCredentials
        case .appleMusic: credentials = AppleMusicAuth.shared.credentials
        }
        guard accounts[index].credentials != credentials else { return }
        var next = accounts
        next[index].credentials = credentials
        try? persist(next)
    }
    func saveAndActivate(provider: MusicProvider, credentials: [String: String], nickname: String) async throws {
        guard provider != .netease, !isSwitching else { throw MusicProviderError.unsupported }
        isSwitching = true
        defer { isSwitching = false }
        if provider == .qishui {
            let verified = try await QishuiMusicAPI.shared.profile(credentials: credentials)
            guard QishuiMusicAPI.string(verified["id"]) == credentials["userid"] else { throw QishuiError.expiredLogin }
        } else if provider == .bodian {
            guard try await BodianMusicAPI.shared.validity(credentials: credentials) == .valid else { throw BodianError.authRequired }
        } else if provider == .appleMusic {
            guard AppleMusicAuth.validSession(credentials) else { throw AppleMusicError.authRequired }
        }
        try Task.checkCancellation()
        try rememberCurrent()
        let userID: String
        if provider == .qq {
            let candidate = QQMusicAuth(persistsSession: false)
            candidate.importCookies(credentials, nickname: nickname)
            userID = candidate.uin
        } else { userID = credentials["userid"] ?? "" }
        guard !userID.isEmpty else { throw MusicProviderError.missingTrack }
        let id = "\(provider.rawValue):\(userID)"
        var item = MusicAccount(id: id, provider: provider, userID: userID, nickname: nickname, credentials: credentials)
        if let avatar = credentials["avatar"], !avatar.isEmpty { item.avatarURL = avatar }
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
        if provider == .qq { QQMusicAuth.shared.importCookies(credentials, nickname: nickname) }
        else if provider == .qishui { try QishuiMusicAPI.shared.restore(credentials) }
        else if provider == .bodian { try BodianMusicAPI.shared.restore(credentials) }
        else if provider == .appleMusic { try AppleMusicAuth.shared.restore(credentials) }
        else { KugouMusicAuth.shared.restore(credentials) }
        AggregateMode.shared.setEnabled(true, provider: provider)
        await activate(provider)
    }

    /// Saves a QR-scanned account to the list without switching platform or replacing the active session.
    /// When nobody is signed in, the new account becomes active and its platform is selected.
    @discardableResult
    func addAccount(provider: MusicProvider, credentials: [String: String], nickname: String) async throws -> MusicAccount {
        guard !isSwitching else { throw MusicProviderError.unsupported }
        var name = nickname
        var avatar: String?
        let userID: String
        switch provider {
        case .netease:
            let client = NeteaseClient(configuration: .ephemeral, persistsCookies: false)
            client.setCookies(credentials)
            let data = try await client.eapi("/nuser/account/get")
            guard let profile = try client.decoded(NeteaseAPI.AccountResponse.self, from: data).profile else { throw NeteaseAPIError.needLogin }
            userID = String(profile.userId)
            if !profile.nickname.isEmpty { name = profile.nickname }
            avatar = profile.avatarUrl
        case .qq:
            let candidate = QQMusicAuth(persistsSession: false)
            candidate.importCookies(credentials, nickname: nickname)
            userID = candidate.uin
            // The QR answer only carries the account ID; read the nickname and avatar like NetEase does.
            let profile = await Self.qqProfile(candidate)
            name = profile.nickname ?? name
            avatar = profile.avatar
        case .qishui:
            let verified = try await QishuiMusicAPI.shared.profile(credentials: credentials)
            guard QishuiMusicAPI.string(verified["id"]) == credentials["userid"] else { throw QishuiError.expiredLogin }
            userID = credentials["userid"] ?? ""
        case .kugou:
            userID = credentials["userid"] ?? ""
        case .bodian:
            guard try await BodianMusicAPI.shared.validity(credentials: credentials) == .valid else { throw BodianError.authRequired }
            userID = credentials["userid"] ?? ""
            avatar = credentials["avatar"]
        case .appleMusic:
            guard AppleMusicAuth.validSession(credentials) else { throw AppleMusicError.authRequired }
            userID = credentials["userid"] ?? ""
            avatar = credentials["avatar"]
        }
        try Task.checkCancellation()
        guard !userID.isEmpty, userID != "0" else { throw MusicProviderError.missingTrack }
        try rememberCurrent()
        let id = "\(provider.rawValue):\(userID)"
        var item = MusicAccount(id: id, provider: provider, userID: userID, nickname: name, credentials: credentials)
        let existing = accounts.first { $0.id == id }
        item.membership = existing?.membership
        item.avatarURL = avatar.flatMap { $0.isEmpty ? nil : $0 } ?? existing?.avatarURL
        var next = accounts.filter { $0.id != id }; next.append(item)
        try persist(next)
        if provider == .appleMusic {
            try AppleMusicAuth.shared.restore(credentials)
        }
        let account = AccountStore.shared
        // A platform's first account is used right away; with no base session it also becomes the base.
        if !next.contains(where: { $0.provider == provider && $0.id != id }) {
            AggregateMode.shared.setEnabled(true, provider: provider)
        }
        if !account.hasAuthCookie { await AggregateMode.shared.adoptBase() }
        await AggregateMode.shared.refresh(force: true)
        return item
    }

    func addedMessage(for item: MusicAccount) -> String {
        AggregateMode.shared.isUsing(item) ? "已启用\(item.nickname)" : "已添加\(item.nickname)，可在账号列表中启用"
    }

    private func activate(_ provider: MusicProvider) async {
        MusicProviderContext.shared.activate(provider)
        await AccountStore.shared.changeProvider(provider)
    }
    func forgetCurrent() throws {
        guard let id = currentID else { return }
        try persist(accounts.filter { $0.id != id })
    }
    func remove(_ item: MusicAccount) async throws {
        guard !isSwitching else { return }
        if currentID == item.id {
            try await AccountStore.shared.logout()
        } else {
            let wasLive = liveUserID(of: item.provider) == item.userID
            try persist(accounts.filter { $0.id != item.id })
            // Another saved account of the platform takes over in refresh.
            if wasLive, !accounts.contains(where: { $0.provider == item.provider }) { try clearSession(of: item.provider) }
            await AggregateMode.shared.refresh(force: true)
        }
    }

    private func clearSession(of provider: MusicProvider) throws {
        switch provider {
        case .netease: try NeteaseClient.shared.clearAuthCookies()
        case .qq: QQMusicAuth.shared.logout()
        case .qishui: try QishuiMusicAPI.shared.logout()
        case .bodian: try BodianMusicAPI.shared.logout()
        case .kugou: KugouMusicAuth.shared.logout()
        case .appleMusic: try AppleMusicAuth.shared.logout()
        }
    }
}
