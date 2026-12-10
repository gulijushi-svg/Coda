import Foundation
import Testing
@testable import CodaCore

@Suite("Custom source tests")
struct CustomSourceTests {
    /// A self-contained script: no network, but it exercises init, the request
    /// event, timers and the crypto/buffer helpers.
    private static let script = #"""
    /**
     * @name Fixture Source
     * @description For tests
     * @version 1.2.0
     * @author Coda
     */
    const { EVENT_NAMES, on, send, utils } = globalThis.lx
    on(EVENT_NAMES.request, ({ source, action, info }) => new Promise((resolve, reject) => {
      if (action !== 'musicUrl') return reject(new Error('unsupported'))
      setTimeout(() => {
        const md5 = utils.crypto.md5('abc')
        const b64 = utils.buffer.bufToString(utils.buffer.from('音源'), 'base64')
        const back = utils.buffer.bufToString(utils.buffer.from(b64, 'base64'), 'utf8')
        resolve(`https://example.com/${source}/${info.musicInfo.songmid}?q=${info.type}&md5=${md5}&b64=${encodeURIComponent(b64)}&back=${encodeURIComponent(back)}`)
      }, 5)
    }))
    send(EVENT_NAMES.inited, {
      sources: {
        wy: { name: 'wy', type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k', 'flac'] },
        kw: { name: 'kw', type: 'music', actions: ['musicUrl'], qualitys: ['128k'] },
        tx: { name: 'tx', type: 'lyric', actions: ['lyric'], qualitys: [] },
      },
    })
    """#

    @Test func readsTheScriptHeader() {
        let header = CustomSourceStore.header(of: Self.script)
        #expect(header["name"] == "Fixture Source")
        #expect(header["version"] == "1.2.0")
        #expect(header["author"] == "Coda")
        #expect(CustomSourceStore.header(of: "const a = 1 /* @name Late */").isEmpty)
    }

    @Test func runsAnLXScript() async throws {
        let runtime = LXScriptRuntime(name: "fixture")
        defer { runtime.close() }
        let capabilities = try await runtime.load(script: Self.script, info: ["name": "Fixture Source"])
        #expect(capabilities == ["wy": ["128k", "320k", "flac"], "kw": ["128k"]])
        let address = try await runtime.musicURL(platform: "wy", quality: "flac", musicInfo: ["songmid": "42"])
        let url = try #require(URLComponents(string: address))
        #expect(url.path == "/wy/42")
        let query = Dictionary(uniqueKeysWithValues: (url.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["q"] == "flac")
        #expect(query["md5"] == "900150983cd24fb0d6963f7d28e17f72")
        #expect(query["b64"] == Data("音源".utf8).base64EncodedString())
        #expect(query["back"] == "音源")
    }

    @Test func reportsScriptErrors() async {
        let runtime = LXScriptRuntime(name: "broken")
        defer { runtime.close() }
        await #expect(throws: LXScriptRuntime.RuntimeError.self) {
            _ = try await runtime.load(script: "throw new Error('boom')", info: [:])
        }
    }

    @Test func stepsDownThroughTheDeclaredTiers() {
        #expect(CustomUnblockSource.tokens(for: .hires, declared: ["128k", "320k", "flac"]) == ["flac", "320k", "128k"])
        #expect(CustomUnblockSource.tokens(for: .standard, declared: ["flac"]) == ["flac"])
        #expect(CustomUnblockSource.tokens(for: .exhigh, declared: []) == ["320k", "128k"])
        #expect(CustomUnblockSource.platforms(for: .bodian, declared: ["kw": [], "wy": []]) == ["kw", "wy"])
    }

    @Test func acceptsAddressesWithUnescapedText() {
        #expect(LXScriptRuntime.url("https://a.example/周杰伦 晴天.mp3?k=%E6%99%B4")?.absoluteString
                == "https://a.example/%E5%91%A8%E6%9D%B0%E4%BC%A6%20%E6%99%B4%E5%A4%A9.mp3?k=%E6%99%B4")
    }

    /// Two songs asking at once (playback and prefetch) share one load, and
    /// both must get the runtime.
    @Test @MainActor func concurrentFirstUsesShareOneLoad() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let source = try await CustomSourceStore(fileURL: file).importScript(Data(Self.script.utf8), fileName: "fixture.js")
        let store = CustomSourceStore(fileURL: file)
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<8 { group.addTask { try await store.runtime(for: source.id).1.count } }
            for try await count in group { #expect(count == 2) }
        }
    }

    @Test @MainActor func aFailingScriptExplainsItself() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        /** @name 失效音源 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => Promise.reject(new Error('卡密已过期')))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k', '320k'] } } })
        """
        let store = CustomSourceStore(fileURL: file)
        try await store.importScript(Data(script.utf8), fileName: "x.js")
        let query = UnblockQuery(origin: .netease, title: "歌", artists: ["人"], album: "", durationMS: 1000, neteaseID: 1)
        do {
            _ = try await CustomUnblockSource().resolve(query, quality: .exhigh, store: store)
            Issue.record("expected a failure")
        } catch {
            #expect(error.localizedDescription.contains("卡密已过期"))
        }
    }

    /// A script that answers `wy` after `delay` ms, with an address or an error.
    private static func timedScript(_ name: String, delay: Int, address: String?) -> String {
        let answer = address.map { "resolve('\($0)')" } ?? "reject(new Error('\(name) 没有这首歌'))"
        return """
        /** @name \(name) */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => new Promise((resolve, reject) => setTimeout(() => \(answer), \(delay))))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
    }

    @MainActor
    private func store(_ scripts: [String]) async throws -> (CustomSourceStore, URL) {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        let store = CustomSourceStore(fileURL: file)
        for (index, script) in scripts.enumerated() {
            try await store.importScript(Data(script.utf8), fileName: "s\(index).js")
        }
        return (store, file)
    }

    private static let parallelQuery = UnblockQuery(origin: .netease, title: "歌", artists: ["人"], album: "",
                                                    durationMS: 1000, neteaseID: 1)

    /// Scripts look at the same time, so two slow ones cost one wait, and a
    /// later script's answer is used once the earlier one has failed.
    @Test @MainActor func scriptsLookAtTheSameTime() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 1500, address: nil),
            Self.timedScript("乙", delay: 1500, address: "https://127.0.0.1:1/b.mp3"),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let clock = ContinuousClock()
        let start = clock.now
        let stream = try await CustomUnblockSource().resolve(Self.parallelQuery, quality: .standard, store: store)
        #expect(stream?.url.path == "/b.mp3")
        #expect(clock.now - start < .milliseconds(2800))
    }

    /// A faster later script waits for an earlier one still inside its window.
    @Test @MainActor func earlierScriptStillWins() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 400, address: "https://127.0.0.1:1/a.mp3"),
            Self.timedScript("乙", delay: 0, address: "https://127.0.0.1:1/b.mp3"),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let stream = try await CustomUnblockSource().resolve(Self.parallelQuery, quality: .standard, store: store)
        #expect(stream?.url.path == "/a.mp3")
    }

    /// Past the window, a ready later script no longer waits.
    @Test @MainActor func windowEndsTheWait() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 6000, address: "https://127.0.0.1:1/a.mp3"),
            Self.timedScript("乙", delay: 0, address: "https://127.0.0.1:1/b.mp3"),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        let stream = try await CustomUnblockSource().resolve(Self.parallelQuery, quality: .standard, store: store,
                                                             preferenceWindow: 0.5)
        #expect(stream?.url.path == "/b.mp3")
    }

    /// Every script's reason survives, in list order.
    @Test @MainActor func everyScriptExplainsItself() async throws {
        let (store, file) = try await store([
            Self.timedScript("甲", delay: 200, address: nil),
            Self.timedScript("乙", delay: 0, address: nil),
        ])
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            _ = try await CustomUnblockSource().resolve(Self.parallelQuery, quality: .standard, store: store)
            Issue.record("expected a failure")
        } catch {
            let message = error.localizedDescription
            let first = try #require(message.range(of: "「甲」"))
            let second = try #require(message.range(of: "「乙」"))
            #expect(first.lowerBound < second.lowerBound)
        }
    }

    @Test @MainActor func latencyCheckReportsWhyItFailed() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        /** @name 失效音源 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => Promise.reject(new Error('卡密已过期')))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
        let store = CustomSourceStore(fileURL: file)
        let source = try await store.importScript(Data(script.utf8), fileName: "x.js")
        let check = store.measureLatency(source.id)
        #expect(store.isMeasuringLatency)
        await check?.value
        guard case .failed(let message) = store.latencies[source.id] else {
            Issue.record("expected a failure")
            return
        }
        #expect(message.contains("卡密已过期"))
        store.setEnabled(source.id, false)
        #expect(store.latencies[source.id] == nil)
        #expect(store.measureLatency(source.id) == nil)
    }

    /// Turning a script off mid-check must not leave a stale result behind.
    @Test @MainActor func unloadingDropsARunningLatencyCheck() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let script = """
        /** @name 无响应音源 */
        const { EVENT_NAMES, on, send } = globalThis.lx
        on(EVENT_NAMES.request, () => new Promise(() => {}))
        send(EVENT_NAMES.inited, { sources: { wy: { type: 'music', actions: ['musicUrl'], qualitys: ['128k'] } } })
        """
        let store = CustomSourceStore(fileURL: file)
        let source = try await store.importScript(Data(script.utf8), fileName: "x.js")
        let check = store.measureLatency(source.id)
        store.setEnabled(source.id, false)
        await check?.value
        #expect(store.latencies[source.id] == nil)
        #expect(!store.isMeasuringLatency)
    }

    @Test func picksTheClosestDeclaredTier() {
        let declared = ["128k", "320k", "flac"]
        #expect(CustomUnblockSource.token(for: .standard, declared: declared) == "128k")
        #expect(CustomUnblockSource.token(for: .exhigh, declared: declared) == "320k")
        #expect(CustomUnblockSource.token(for: .hires, declared: declared) == "flac")
        #expect(CustomUnblockSource.token(for: .lossless, declared: ["320k"]) == "320k")
        #expect(CustomUnblockSource.token(for: .standard, declared: ["flac"]) == "flac")
        #expect(CustomUnblockSource.token(for: .lossless, declared: []) == "flac")
    }

    @Test func triesTheTracksOwnPlatformFirst() {
        let declared: LXScriptRuntime.Capabilities = ["wy": [], "tx": [], "kg": [], "kw": []]
        #expect(CustomUnblockSource.platforms(for: .qq, declared: declared) == ["tx", "wy", "kg"])
        #expect(CustomUnblockSource.platforms(for: .qishui, declared: declared) == ["wy", "tx", "kg"])
        #expect(CustomUnblockSource.platforms(for: .netease, declared: ["kg": []]) == ["kg"])
    }

    @Test @MainActor func importsReplaceSourcesWithTheSameName() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let store = CustomSourceStore(fileURL: file)
        let first = try await store.importScript(Data(Self.script.utf8), fileName: "fixture.js")
        let second = try await store.importScript(Data(Self.script.utf8), fileName: "fixture.js")
        #expect(store.sources.count == 1)
        #expect(first.id == second.id)
        #expect(store.sources[0].capabilities?["wy"] == ["128k", "320k", "flac"])
        #expect(CustomSourceStore(fileURL: file).sources.map(\.name) == ["Fixture Source"])
        await #expect(throws: CustomSourceStore.ImportError.self) {
            _ = try await store.importScript(Data("hello".utf8), fileName: "x.txt")
        }
        store.remove(first.id)
        #expect(store.sources.isEmpty)
    }

    @Test @MainActor func clipboardExportRoundTrips() async throws {
        let first = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        let second = FileManager.default.temporaryDirectory.appendingPathComponent("custom-sources-\(UUID().uuidString).json")
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
        }
        let source = CustomSourceStore(fileURL: first)
        let imported = try await source.importScript(Data(Self.script.utf8), fileName: "fixture.js")
        let untitled = "const { EVENT_NAMES, send } = globalThis.lx\nsend(EVENT_NAMES.inited, { sources: {} })"
        try await source.importScript(Data(untitled.utf8), fileName: "我的音源.js")
        source.setEnabled(imported.id, false)
        let exported = try source.exportData()

        let target = CustomSourceStore(fileURL: second)
        #expect(try await target.importData(exported) == 2)
        #expect(target.sources.map(\.name) == ["Fixture Source", "我的音源"])
        #expect(target.sources.map(\.isEnabled) == [false, true])
        // A pasted script imports as one source.
        #expect(try await target.importData(Self.script) == 1)
        #expect(target.sources.count == 2)
        await #expect(throws: CustomSourceStore.ImportError.self) { _ = try await target.importData("   ") }
    }

    @MainActor @Test func versionKeepsASingleV() {
        func source(_ version: String, _ author: String = "") -> CustomSource {
            CustomSource(id: "x", name: "x", summary: "", version: version, author: author, homepage: "",
                         script: "", sourceURL: nil, isEnabled: true, importedAt: Date(), capabilities: nil)
        }
        #expect(CustomSourcesPage.detail(source("5")) == "v5")
        #expect(CustomSourcesPage.detail(source("v5", "w")) == "v5 · w")
        #expect(CustomSourcesPage.detail(source("V3.0.0")) == "V3.0.0")
        #expect(CustomSourcesPage.detail(source("")) == nil)
    }
}
