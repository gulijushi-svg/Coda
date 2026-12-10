import Combine
import Foundation

/// With 音源自动优选 on, each song that starts on its platform's own stream is
/// compared with the custom sources once; a source serving a strictly higher
/// tier takes over at the current position.
@MainActor
final class AutoSourcePreference {
    static let shared = AutoSourcePreference()

    private var observation: AnyCancellable?
    private var evaluatedTrackID: Int?
    private var task: Task<Void, Never>?

    private init() {}

    func attach(to player: PlayerService) {
        observation = player.$servedQuality.combineLatest(player.$currentTrack.map { $0?.id })
            .receive(on: DispatchQueue.main)
            .sink { [weak self, weak player] served, id in
                guard let self, let player else { return }
                self.consider(player: player, trackID: id, served: served)
            }
    }

    private func consider(player: PlayerService, trackID: Int?, served: String?) {
        if trackID != evaluatedTrackID {
            task?.cancel()
            task = nil
        }
        guard SettingsManager.shared.autoPreferSource, let trackID, trackID != evaluatedTrackID,
              served != nil, let track = player.currentTrack, track.id == trackID,
              !Self.shouldSkipAutoPreference(for: track, isTrial: player.isTrial),
              player.currentUnblockSourceID == nil, !player.playsDownloadedCopy,
              DownloadManager.shared.network.connected, CustomSourceStore.shared.hasEnabledSources else { return }
        let official = Self.officialRank(served: served, trial: player.isTrial)
        // Custom sources top out at high-resolution lossless.
        guard official < DownloadSourceSearch.rank(.hires) else { return }
        evaluatedTrackID = trackID
        task = Task { [weak player] in
            let search = DownloadSourceSearch(track: track, firstFoundOnly: true)
            await search.run()
            guard !Task.isCancelled, let player, player.currentTrack?.id == trackID,
                  !Self.shouldSkipAutoPreference(for: track, isTrial: player.isTrial),
                  player.currentUnblockSourceID == nil, !player.playsDownloadedCopy,
                  let best = search.best,
                  DownloadSourceSearch.rank(best.found.quality) > Self.officialRank(served: player.servedQuality,
                                                                                     trial: player.isTrial)
            else { return }
            await player.switchSource(to: .custom(best.pin))
        }
    }

    /// Full-length signed-in Apple Music playback stays on Apple Music's own engine
    /// unless the listener manually picks a custom source in `PlaybackSourcePicker`.
    static func shouldSkipAutoPreference(for track: Track, isTrial: Bool) -> Bool {
        track.platformSong?.source == .appleMusic && !isTrial
    }

    /// A preview counts as nothing to keep.
    static func officialRank(served: String?, trial: Bool) -> Int {
        guard !trial, let quality = served.flatMap(AudioQuality.init(rawValue:)) else { return -1 }
        return DownloadSourceSearch.rank(quality)
    }
}
