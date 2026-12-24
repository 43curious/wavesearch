import Combine
import SwiftUI

struct SavedSearch: Codable, Hashable {
    let query: String
    /// Nil searches every library.
    let folderId: Int?
}

/// Searches the user saved, and the latest ones that found something.
@MainActor
final class SearchMemory: ObservableObject {
    static let savedKey = "ws_saved_searches_v1"
    static let recentKey = "ws_recent_searches_v1"
    static let recentLimit = 15

    @Published private(set) var saved: [SavedSearch]
    @Published private(set) var recent: [String]
    private let preferences: UserDefaults
    private var settling: Task<Void, Never>?

    init(preferences: UserDefaults) {
        self.preferences = preferences
        saved = preferences.data(forKey: Self.savedKey).flatMap { try? JSONDecoder().decode([SavedSearch].self, from: $0) } ?? []
        recent = preferences.stringArray(forKey: Self.recentKey) ?? []
    }

    func toggle(_ search: SavedSearch) {
        if let index = saved.firstIndex(of: search) { saved.remove(at: index) } else { saved.append(search) }
        preferences.set(try? JSONEncoder().encode(saved), forKey: Self.savedKey)
    }

    /// Remembers a query once typing has paused and `isUseful` still holds.
    func settle(_ query: String, after delay: Duration = .seconds(2), isUseful: @escaping @MainActor () -> Bool) {
        settling?.cancel()
        guard !query.isEmpty else { return }
        settling = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, isUseful() else { return }
            self?.remember(query)
        }
    }

    private func remember(_ query: String) {
        // A pause in the middle of typing leaves the beginning of this query.
        if let latest = recent.first, query.hasPrefix(latest) { recent.removeFirst() }
        recent.removeAll { $0 == query }
        recent.insert(query, at: 0)
        recent = Array(recent.prefix(Self.recentLimit))
        preferences.set(recent, forKey: Self.recentKey)
    }

    func clearRecent() {
        settling?.cancel()
        recent = []
        preferences.removeObject(forKey: Self.recentKey)
    }
}

struct SearchMemoryMenu: View {
    let store: AppStore
    @ObservedObject var search: SearchState
    @ObservedObject var memory: SearchMemory

    private var current: SavedSearch? {
        let query = search.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty ? nil : SavedSearch(query: query, folderId: search.selectedFolderId)
    }

    var body: some View {
        Menu {
            if let current {
                Button(memory.saved.contains(current) ? "Remove from Saved Searches" : "Save This Search") { memory.toggle(current) }
            }
            if !memory.saved.isEmpty {
                Section("Saved Searches") {
                    ForEach(memory.saved, id: \.self) { saved in
                        Button { store.run(saved) } label: { Text(verbatim: title(saved)) }
                    }
                }
            }
            if !memory.recent.isEmpty {
                Section("Recent Searches") {
                    ForEach(memory.recent, id: \.self) { query in
                        Button { store.search(query) } label: { Text(verbatim: query) }
                    }
                }
                Button("Clear Recent Searches") { memory.clearRecent() }
            }
            if current == nil, memory.saved.isEmpty, memory.recent.isEmpty { Text("No Searches Yet") }
        } label: {
            Image(systemName: "clock.arrow.circlepath").font(.system(size: 13, weight: .medium))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Saved and recent searches")
        .accessibilityLabel("Saved and Recent Searches")
    }

    private func title(_ saved: SavedSearch) -> String {
        guard let id = saved.folderId, let folder = store.folders.first(where: { $0.id == id }) else { return saved.query }
        return "\(saved.query) — \(folder.name)"
    }
}

extension AppStore {
    /// A search saved in a removed library covers every library.
    func run(_ saved: SavedSearch) {
        search.selectedFolderId = folders.contains { $0.id == saved.folderId } ? saved.folderId : nil
        lastSearchRequest = ""
        search(saved.query)
    }
}
