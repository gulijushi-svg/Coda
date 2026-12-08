#if os(macOS)
import Combine
import Sparkle
import SwiftUI

/// Wraps Sparkle's standard updater so SwiftUI menus can observe its state.
@MainActor
final class UpdaterManager: ObservableObject {
    static let shared = UpdaterManager()

    @Published private(set) var canCheckForUpdates = false

    private let controller: SPUStandardUpdaterController?

    private init() {
        // Update checks/prompts are disabled entirely.
        controller = nil
    }

    /// Toggle Sparkle's scheduled update checks (#42).
    func setAutomaticChecks(_ enabled: Bool) {}

    func checkForUpdates() {}
}

struct CheckForUpdatesButton: View {
    var body: some View {
        EmptyView()
    }
}
#else
import SwiftUI

struct CheckForUpdatesButton: View {
    var body: some View {
        EmptyView()
    }
}
#endif
