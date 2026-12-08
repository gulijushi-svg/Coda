import Combine
import SwiftUI
#if os(macOS)
import CoreGraphics
#endif

/// Qishui's listening modes: two rows of cards that scroll sideways.
struct QishuiScenesModule: View {
    let scenes: [QishuiListeningScene]
    let isLoading: Bool
    #if os(macOS)
    @State private var modeIcons: [String: CGImage] = [:]
    #endif

    var body: some View {
        let shown = scenes.isEmpty ? QishuiListeningScene.preferences : scenes
        #if os(macOS)
        QishuiSceneShelf(scenes: shown, isLoading: isLoading, modeIcons: modeIcons)
            .task {
                let icons = await ListeningModeIcons.thumbnails.value
                if !Task.isCancelled { modeIcons = icons }
            }
        #else
        QishuiSceneShelf(scenes: shown, isLoading: isLoading)
        #endif
    }
}

/// The listening-mode cards. Kept apart from the page so playback state
/// changes re-render only this shelf, and only when the shown scene actually
/// changes — not on every PlayerService publish.
private struct QishuiSceneShelf: View {
    private static let rows = 2
    private static let spacing: CGFloat = 10

    let scenes: [QishuiListeningScene]
    let isLoading: Bool
    #if os(macOS)
    let modeIcons: [String: CGImage]
    #endif
    @State private var playback = Playback()
    @State private var coverURL: URL?
    @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1
    private let player = PlayerService.shared

    private struct Playback: Equatable {
        var mode: String?
        var isPending = false
        var isPlaying = false
    }

    private var height: CGFloat {
        let rows = CGFloat(isLoading ? Self.rows : min(scenes.count, Self.rows))
        return rows * ListeningModeCard.side * scale + (rows - 1) * Self.spacing
    }

    var body: some View {
        Group {
            // A container of its own: placeholders sharing the lazy stack of the
            // cards were kept in the places of columns that had arrived.
            if isLoading { loadingShelf } else { shelf }
        }
        .padding(.vertical, 14)
        .background { shelfBackground }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("qishuiListeningModes")
        .onReceive(player.$currentTrack.map { $0?.album.picUrl?.resizedImageURL(512) }.removeDuplicates()) { coverURL = $0 }
        .onReceive(player.$pendingQishuiScene.combineLatest(player.$source, player.$isPlaying)
            .map { pending, source, isPlaying in Self.playback(pending: pending, source: source, isPlaying: isPlaying) }
            .removeDuplicates()) { playback = $0 }
    }

    /// Like Qishui's own mode page: the panel takes its color from the
    /// playing song's cover, blurred and darkened behind white cards.
    private var shelfBackground: some View {
        ZStack {
            Color(red: 0.13, green: 0.14, blue: 0.18)
            if let coverURL {
                AsyncImage(url: coverURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.clear
                }
                .blur(radius: 45)
                .overlay(Color.black.opacity(0.42))
            }
        }
        .animation(.easeInOut(duration: 0.6), value: coverURL)
    }

    private var shelf: some View {
        let columns = (scenes.count + Self.rows - 1) / Self.rows
        return HorizontalPagingScrollView(itemCount: columns, resetKey: scenes.first?.id, pageSize: 10,
                                          horizontalInset: Theme.Layout.contentInset,
                                          spacing: Self.spacing) { visibleCount in
            LazyHStack(alignment: .top, spacing: Self.spacing) {
                ForEach(0..<visibleCount, id: \.self) { column in
                    VStack(spacing: Self.spacing) {
                        ForEach(0..<Self.rows, id: \.self) { row in
                            if let scene = sceneAt(row: row, column: column, columns: columns) {
                                card(scene)
                            }
                        }
                    }
                }
            }
            .frame(height: height, alignment: .top)
        } placeholder: {
            EmptyView()
        }
        .compatScrollClipDisabled()
    }

    private var loadingShelf: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: Self.spacing) {
                VStack(spacing: Self.spacing) {
                    ForEach(scenes.prefix(Self.rows)) { scene in card(scene) }
                    ForEach(0..<max(0, Self.rows - scenes.count), id: \.self) { _ in skeleton }
                }
                ForEach(0..<9, id: \.self) { _ in
                    VStack(spacing: Self.spacing) {
                        ForEach(0..<Self.rows, id: \.self) { _ in skeleton }
                    }
                }
            }
            .frame(height: height, alignment: .top)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .compatScrollClipDisabled()
    }

    /// The shelf fills each column top-to-bottom; indexing across the rows
    /// first keeps the on-screen reading order the same as the list order.
    private func sceneAt(row: Int, column: Int, columns: Int) -> QishuiListeningScene? {
        let index = row * columns + column
        return scenes.indices.contains(index) ? scenes[index] : nil
    }

    private func card(_ scene: QishuiListeningScene) -> some View {
        ListeningModeCard(title: scene.title, mode: scene.mode, icon: modeIcon(for: scene.mode),
                          status: status(of: scene)) {
            player.playQishuiScene(scene)
        }
    }

    private var skeleton: some View {
        SkeletonView(cornerRadius: ListeningModeCard.cornerRadius)
            .frame(width: ListeningModeCard.side * scale, height: ListeningModeCard.side * scale)
            .accessibilityHidden(true)
    }

    private func status(of scene: QishuiListeningScene) -> ListeningModeCard.Status {
        guard scene.mode == playback.mode else { return .idle }
        return playback.isPending ? .loading : .current(isPlaying: playback.isPlaying)
    }

    private static func playback(pending: QishuiListeningScene?, source: PlaySource, isPlaying: Bool) -> Playback {
        if let pending { return .init(mode: pending.mode, isPending: true) }
        guard let feed = source.qishuiFeed, case .scene(let scene) = feed.kind else { return .init() }
        return .init(mode: scene.mode, isPlaying: isPlaying)
    }

    private func modeIcon(for mode: String) -> Image {
        #if os(macOS)
        ListeningModeIcons.image(for: mode, in: modeIcons)
        #else
        ListeningModeIcons.image(for: mode)
        #endif
    }
}
