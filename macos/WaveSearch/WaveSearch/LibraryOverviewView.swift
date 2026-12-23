import SwiftUI

struct LibraryOverviewView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 14) {
                    OverviewCard(
                        title: String(localized: "Indexed Sounds"),
                        value: store.totalIndexedFiles.formatted(),
                        detail: String(localized: "Ready for instant prefix search"),
                        systemImage: "bolt.fill"
                    )
                    OverviewCard(
                        title: String(localized: "Libraries"),
                        value: store.folders.count.formatted(),
                        detail: String(localized: "Keep source drives mounted for smooth access"),
                        systemImage: "externaldrive.fill.badge.checkmark"
                    )
                }

                Text("Libraries")
                    .font(.system(size: 18, weight: .semibold))

                if store.folders.isEmpty {
                    ContentUnavailableView(
                        "Add your first library",
                        systemImage: "folder.badge.plus",
                        description: Text("Index a folder to start searching, previewing, and dragging clips into your editor.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .background(AppTheme.panelRaised, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                } else {
                    LazyVStack(spacing: 12) {
                        ForEach(store.folders) { folder in
                            HStack(spacing: 14) {
                                Image(systemName: folder.isMissing ? "externaldrive.badge.xmark" : "folder.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(folder.isMissing ? .red : AppTheme.accent)
                                    .frame(width: 24)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(folder.name)
                                        .font(.system(size: 14, weight: .semibold))
                                    Text(folder.path)
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }

                                Spacer()

                                Text(folder.isMissing ? String(localized: "Missing") : LocalizedText.count(folder.fileCount, .files))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(folder.isMissing ? .red : .secondary)
                            }
                            .padding(16)
                            .background(AppTheme.panelRaised, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                        }
                    }
                }
            }
            .padding(24)
        }
    }
}

private struct OverviewCard: View {
    let title: String
    let value: String
    let detail: String
    let systemImage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(AppTheme.accent)

            Text(title)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)

            Text(value)
                .font(.system(size: 34, weight: .bold, design: .rounded))

            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(AppTheme.panelRaised, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.45), lineWidth: 1)
        )
    }
}
