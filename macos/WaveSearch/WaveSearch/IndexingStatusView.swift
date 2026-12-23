import SwiftUI
import Foundation

/// Observes only scan/refinement progress, so frequent background updates
/// redraw this button and its popover rather than the whole header.
struct IndexingStatusButton: View {
    let store: AppStore
    @ObservedObject var progress: IndexingProgress
    @ObservedObject var settings: SettingsState
    @State private var showsPopover = false

    var body: some View {
        if progress.isVisible {
            Button {
                showsPopover.toggle()
            } label: {
                HStack(spacing: 6) {
                    if progress.isIndexing {
                        InlineSpinner(size: 11, lineWidth: 1.5)
                    } else if settings.isRefinementPaused {
                        Image(systemName: "pause.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    } else if progress.hasRefinementBlocker {
                        Image(systemName: "clock.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.orange)
                    } else {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(.green)
                    }
                    Text(progress.indexingPhase.isEmpty ? String(localized: "Indexing") : progress.indexingPhase)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(AppTheme.panelRaised, in: Capsule())
                .overlay(Capsule().strokeBorder(AppTheme.hairline, lineWidth: 1))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Indexing and refinement status")
            .accessibilityValue([progress.indexingPhase, progress.indexingProgress].filter { !$0.isEmpty }.joined(separator: ". "))
            .popover(isPresented: $showsPopover, arrowEdge: .bottom) {
                IndexingProgressPopover(progress: progress, settings: settings)
                    .environmentObject(store)
            }
        }
    }
}

private struct IndexingProgressPopover: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var progress: IndexingProgress
    @ObservedObject var settings: SettingsState

    private var isScanning: Bool { store.isMetadataScanning }
    private var modeBinding: Binding<RefinementMode> {
        Binding(get: { settings.refinementMode }, set: { store.setRefinementMode($0) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                if progress.isIndexing {
                    InlineSpinner(size: 15, lineWidth: 2)
                } else if settings.isRefinementPaused {
                    Image(systemName: "pause.circle.fill")
                        .foregroundStyle(.orange)
                } else if progress.hasRefinementBlocker {
                    Image(systemName: "clock.fill")
                        .foregroundStyle(.orange)
                } else {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
                Text(progress.indexingPhase.isEmpty ? String(localized: "Indexing") : progress.indexingPhase)
                    .font(.system(size: 13, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isScanning {
                scanProgress
            } else {
                Picker("Refinement", selection: modeBinding) {
                    ForEach(RefinementMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text(settings.refinementMode.summary)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Divider()
                queueRows
            }

            if let action {
                HStack {
                    Spacer()
                    action
                }
            }
        }
        .padding(16)
        .frame(width: 320)
    }

    private var scanProgress: some View {
        VStack(alignment: .leading, spacing: 6) {
            if progress.indexingExpectedCount > 0 {
                ProgressView(
                    value: min(Double(progress.indexingDiscoveredCount), Double(progress.indexingExpectedCount)),
                    total: Double(progress.indexingExpectedCount)
                )
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            if let started = progress.indexingStartedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let elapsed = max(0, context.date.timeIntervalSince(started))
                    HStack {
                        Text(LocalizedText.count(Int(progress.indexingDiscoveredCount), .filesDiscovered))
                        Spacer()
                        if progress.indexingExpectedCount > progress.indexingDiscoveredCount,
                           progress.indexingDiscoveredCount > 0, elapsed > 1 {
                            let remaining = elapsed * Double(progress.indexingExpectedCount - progress.indexingDiscoveredCount) / Double(progress.indexingDiscoveredCount)
                            Text("About \(compactDuration(remaining)) remaining")
                        }
                    }
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(.secondary)
    }

    private var queueRows: some View {
        let snapshot = progress.refinementSnapshot
        let semanticStatus: String? = settings.refinementMode == .fastOnly
            ? String(localized: "Disabled by Fast only mode")
            : !progress.semanticAvailable
                ? snapshot.semanticConfigured
                    ? String(localized: "Local model will load when policy allows")
                    : String(localized: "Unavailable — install the optional CLAP model")
                : nil
        return Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            queueRow("Waveforms", ready: progress.waveformUniversalCount, pending: progress.waveformPendingCount,
                     skipped: 0, estimate: snapshot.estimate(for: .waveform))
            queueRow("Acoustic", ready: progress.acousticRefinedCount, pending: progress.acousticPendingCount,
                     skipped: progress.acousticFailedCount, estimate: snapshot.estimate(for: .acoustic))
            if let semanticStatus {
                GridRow {
                    Text("Semantic")
                    Text(semanticStatus)
                        .foregroundStyle(.secondary)
                        .gridCellColumns(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } else {
                queueRow("Semantic", ready: progress.semanticRefinedCount, pending: progress.semanticPendingCount,
                         skipped: progress.semanticFailedCount, estimate: snapshot.estimate(for: .semantic))
            }
        }
        .font(.system(size: 11))
    }

    /// One queue: ready of total, skipped only when some were, and a time estimate only while it runs.
    private func queueRow(_ title: LocalizedStringKey, ready: Int64, pending: Int64, skipped: Int64, estimate: String?) -> some View {
        GridRow {
            Text(title)
            ProgressView(value: Double(ready), total: Double(max(ready + pending + skipped, 1)))
                .controlSize(.small)
            VStack(alignment: .trailing, spacing: 1) {
                Text("\(ready.formatted()) of \((ready + pending + skipped).formatted())")
                    .monospacedDigit()
                if skipped > 0 {
                    Text("\(skipped.formatted()) skipped").foregroundStyle(.secondary)
                }
                if let estimate {
                    Text(estimate).foregroundStyle(.secondary)
                }
            }
            .gridColumnAlignment(.trailing)
        }
    }

    @ViewBuilder private var action: (some View)? {
        if isScanning {
            Button("Cancel") { store.cancelIndexing() }
                .controlSize(.small)
        } else if settings.isRefinementPaused {
            Button("Resume") { store.resumeBackgroundRefinement() }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
        } else if settings.refinementMode != .fastOnly {
            Button("Pause") { store.pauseBackgroundRefinement() }
                .controlSize(.small)
        }
    }
}

private func compactDuration(_ seconds: TimeInterval) -> String {
    LocalizedText.duration(seconds)
}

struct InlineSpinner: View {
    let size: CGFloat
    let lineWidth: CGFloat
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0.18, to: 0.88)
            .stroke(AppTheme.accent, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
            .frame(width: size, height: size)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .animation(.linear(duration: 0.8).repeatForever(autoreverses: false), value: spinning)
            .onAppear { spinning = true }
            .accessibilityHidden(true)
    }
}
