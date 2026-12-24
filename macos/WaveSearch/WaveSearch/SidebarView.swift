import SwiftUI

struct SidebarView: View {
    @EnvironmentObject var store: AppStore
    @ObservedObject var search: SearchState
    // Local @State owns the selection — never write directly into @Published from List
    @State private var selection: Int? = nil

    var body: some View {
        List(selection: $selection) {
            Section {
                Label("All Libraries", systemImage: "music.note.list")
                    .tag(Optional<Int>.none)
                    .listRowSeparator(.hidden)
                    .listRowBackground(SidebarRowBackground(isSelected: selection == nil))
            }
            Section("Libraries") {
                ForEach(store.folders) { folder in
                    FolderRow(folder: folder)
                        .tag(Optional(folder.id))
                        .listRowBackground(SidebarRowBackground(isSelected: selection == folder.id))
                        .contextMenu {
                            LibraryFolderActions(folder: folder)
                        }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Libraries")
        .scrollContentBackground(.hidden)
        .background(AppTheme.chrome)
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                Divider()
                Button { store.addFolder() } label: {
                    Label("Add Library", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!store.canModifyLibraries)
                .help("Add a sound library folder")

                if let lastBackendError = store.lastBackendError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(lastBackendError)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.bottom, 10)
                }
            }
            .background(AppTheme.chrome)
        }
        .frame(minWidth: 200)
        // Sync local state → store AFTER render, not during
        .onChange(of: selection) { _, newValue in
            guard search.selectedFolderId != newValue else { return }
            search.selectedFolderId = newValue
            store.refreshSearch()
        }
        // Keep local state in sync if store changes it externally
        .onAppear { selection = search.selectedFolderId }
        .onChange(of: search.selectedFolderId) { _, newValue in
            selection = newValue
        }
    }
}

struct LibraryTabsView: View {
    @EnvironmentObject private var store: AppStore
    @ObservedObject var search: SearchState

    var body: some View {
        HStack(spacing: 8) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        tab(String(localized: "All Libraries"), systemImage: "music.note.list", folderID: nil)
                            .id("all")

                        ForEach(store.folders) { folder in
                            tab(folder.name,
                                systemImage: folder.isMissing ? "externaldrive.badge.xmark" : "folder.fill",
                                folderID: folder.id, isMissing: folder.isMissing)
                                .id(String(folder.id))
                                .help("\(folder.path) · \(folder.isMissing ? String(localized: "Missing drive") : LocalizedText.count(folder.fileCount, .files))")
                                .contextMenu { LibraryFolderActions(folder: folder) }
                        }
                    }
                }
                .scrollIndicators(.hidden)
                .onAppear {
                    proxy.scrollTo(selectedTabID)
                }
                .onChange(of: search.selectedFolderId) { _, _ in
                    proxy.scrollTo(selectedTabID)
                }
            }

            Button { store.addFolder() } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!store.canModifyLibraries)
            .accessibilityLabel("Add Library")
            .help("Add a sound library folder")
        }
    }

    private var selectedTabID: String {
        search.selectedFolderId.map(String.init) ?? "all"
    }

    private func tab(_ title: String, systemImage: String, folderID: Int?, isMissing: Bool = false) -> some View {
        let isSelected = search.selectedFolderId == folderID
        return Button {
            search.selectedFolderId = folderID
            store.refreshSearch()
        } label: {
            Label(title, systemImage: systemImage)
                .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .foregroundStyle(isMissing ? Color.red : (isSelected ? AppTheme.accent : Color.primary))
                .background(isSelected ? AppTheme.accent.opacity(0.16) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(isMissing ? "Missing drive" : "")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help(title)
    }
}

struct LibraryFolderActions: View {
    @EnvironmentObject private var store: AppStore
    let folder: LibraryFolder

    var body: some View {
        Button("Re-index") { store.indexFolder(folder) }
            .disabled(folder.isMissing || !store.canModifyLibraries)
        Button("Deep Re-index") { store.indexFolder(folder, deep: true) }
            .disabled(folder.isMissing || !store.canModifyLibraries)
        Button("Reconnect Library…") { store.reconnectFolder(folder) }
            .disabled(!store.canModifyLibraries)
        Toggle("Share Tags with Your Team", isOn: Binding(get: { folder.sharesTags == true }, set: { store.setSharesTags($0, in: folder) }))
            .disabled(folder.isMissing || !store.canUseLibrary)
        if folder.skipped.total > 0 {
            Button("Show Skipped Files…") { store.skippedFilesFolderID = folder.id }
        }
        Divider()
        Button("Remove", role: .destructive) { store.removeFolder(folder) }
            .disabled(!store.canModifyLibraries)
    }
}

/// Draws the selected library in the theme's accent over the native selection,
/// which uses the fixed asset color and turns gray when the list or window loses
/// focus: solid while focused, tinted otherwise. Opaque in both cases.
private struct SidebarRowBackground: View {
    let isSelected: Bool
    @Environment(\.backgroundProminence) private var prominence

    var body: some View {
        if isSelected {
            let shape = RoundedRectangle(cornerRadius: 8)
            shape
                .fill(AppTheme.chrome)
                .overlay(AppTheme.accent.opacity(prominence == .increased ? 1 : 0.25), in: shape)
                .padding(.horizontal, 10)
        }
    }
}

/// What the last scan could not read, with the reason for each entry.
struct SkippedFilesView: View {
    let folder: LibraryFolder
    let reindex: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Skipped in \(folder.name)").font(.headline)
            Text("These could not be read during the last scan. Everything else was updated, and sounds already in the library stay searchable.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            List(folder.skipped.items, id: \.self) { item in
                HStack(spacing: 8) {
                    Image(systemName: item.isDirectory ? "folder" : "waveform").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(verbatim: item.path).lineLimit(1).truncationMode(.middle).help(item.path)
                        Text(item.reason.title).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)
                .contextMenu {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: folder.path).appendingPathComponent(item.path)])
                    }
                }
            }
            if folder.skipped.total > folder.skipped.items.count {
                Text("Showing the first \(folder.skipped.items.count.formatted()) of \(folder.skipped.total.formatted())")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button("Re-index") { reindex(); dismiss() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520, height: 400)
    }
}

struct FolderRow: View {
    @EnvironmentObject private var store: AppStore
    let folder: LibraryFolder

    private var detail: String {
        if folder.isMissing { return String(localized: "Missing drive") }
        let count = LocalizedText.count(folder.fileCount, .files)
        guard folder.skipped.total > 0 else { return count }
        return String(localized: "\(count) · \(folder.skipped.total.formatted()) skipped")
    }

    var body: some View {
        HStack(spacing: 8) {
            RowIcon(systemName: folder.isMissing ? "externaldrive.badge.xmark" : "folder.fill",
                    color: folder.isMissing ? .red : AppTheme.accent)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 1) {
                Text(folder.name)
                    .lineLimit(1)
                if folder.isMissing {
                    Text("Missing drive")
                        .font(.caption2)
                        .foregroundStyle(.red)
                } else if folder.fileCount > 0 || folder.skipped.total > 0 {
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if folder.skipped.total > 0, !folder.isMissing {
                Spacer(minLength: 0)
                Button { store.skippedFilesFolderID = folder.id } label: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                .buttonStyle(.plain)
                .help("Some files could not be read. Show them.")
            }
        }
        .padding(.vertical, 2)
        .opacity(folder.isMissing ? 0.6 : 1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(folder.name)
        .accessibilityValue(detail)
        .accessibilityActions {
            if folder.skipped.total > 0 {
                Button("Show Skipped Files…") { store.skippedFilesFolderID = folder.id }
            }
        }
        .accessibilityHint(folder.path)
    }
}
