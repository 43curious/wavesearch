import Combine
import Foundation

/// Scan and refinement progress, published separately from `AppStore` so
/// per-file background updates invalidate only the status views that show
/// them, not the results list, sidebar, or player.
@MainActor
final class IndexingProgress: ObservableObject {
    @Published var isIndexing = false
    @Published var refinementSnapshot = RefinementSnapshot(mode: .balanced, activeQueue: nil, blocker: nil)
    @Published var acousticRefinedCount: Int64 = 0
    @Published var acousticPendingCount: Int64 = 0
    @Published var acousticFailedCount: Int64 = 0
    @Published var semanticRefinedCount: Int64 = 0
    @Published var semanticPendingCount: Int64 = 0
    @Published var semanticFailedCount: Int64 = 0
    @Published var semanticAvailable = true
    @Published var waveformUniversalCount: Int64 = 0
    @Published var waveformPendingCount: Int64 = 0
    @Published var indexingProgress = ""
    @Published var indexingPhase = ""
    @Published var indexingDiscoveredCount: UInt64 = 0
    @Published var indexingExpectedCount: UInt64 = 0
    @Published var indexingStartedAt: Date?

    /// Whether the header should show the status button.
    var isVisible: Bool { isIndexing || !indexingProgress.isEmpty }

    /// A paused or blocked state worth flagging; Fast only is a chosen mode.
    var hasRefinementBlocker: Bool {
        refinementSnapshot.blocker != nil && refinementSnapshot.blocker != .fastOnly
    }
}
