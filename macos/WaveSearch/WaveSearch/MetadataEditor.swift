import Combine
import SwiftUI
import WaveSearchKit

/// Descriptive fields stored inside a WAV. The keys are the core's JSON.
nonisolated struct DescriptiveMetadata: Codable, Equatable, Sendable {
    var description = "", fxName = "", catId = "", keywords = "", notes = "", library = "", creatorId = "", sourceId = ""

    /// The fields that differ from `stored`, as the core's JSON.
    func changes(from stored: DescriptiveMetadata) throws -> [String: String] {
        let new = try fields(), old = try stored.fields()
        return new.filter { $0.value != old[$0.key] }
    }

    private func fields() throws -> [String: String] {
        try JSONDecoder().decode([String: String].self, from: JSONEncoder().encode(self))
            .mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    /// Blocking file access.
    static func read(_ path: String) throws -> DescriptiveMetadata {
        guard let text = ws_metadata_read_v1(path) else { throw MetadataEditError.last() }
        defer { ws_selects_json_free_v1(text) }
        return try JSONDecoder().decode(Self.self, from: Data(String(cString: text).utf8))
    }

    /// The Universal Category System name these fields give the file.
    func ucsName(for path: String) -> String? {
        guard let json = try? JSONEncoder().encode(self),
              let text = ws_metadata_ucs_name_v1(path, String(decoding: json, as: UTF8.self)) else { return nil }
        defer { ws_selects_json_free_v1(text) }
        return String(cString: text)
    }
}

nonisolated struct MetadataEditError: LocalizedError, Equatable {
    let reason: String
    static func last() -> MetadataEditError {
        MetadataEditError(reason: ws_last_error_message().map { String(cString: $0) } ?? "")
    }

    var errorDescription: String? {
        switch reason {
        case "MetadataNotEditable": String(localized: "WaveSearch can only write metadata into standard WAV files.")
        case "IncompleteUCSName": String(localized: "A UCS name needs a category.")
        case "PathAlreadyExists": String(localized: "Another file already has that name.")
        case "StaleContentIdentity": String(localized: "The file changed after it was indexed. Re-index its library first.")
        case "AccessDenied", "PermissionDenied": String(localized: "The file is read-only.")
        default: reason
        }
    }
}

nonisolated struct UCSCategory: Identifiable, Sendable {
    let id, category, subcategory: String

    static let all: [UCSCategory] = String(cString: ws_ucs_categories_v1()).split(whereSeparator: \.isNewline).compactMap {
        let parts = $0.split(separator: "\t").map(String.init)
        return parts.count == 3 ? UCSCategory(id: parts[0], category: parts[1], subcategory: parts[2]) : nil
    }
    static let groups: [(category: String, entries: [UCSCategory])] = {
        let byCategory = Dictionary(grouping: all, by: \.category)
        return byCategory.keys.sorted().map { ($0, byCategory[$0]!) }
    }()
}

/// The sounds whose metadata sheet is open, and how the last edit went.
@MainActor
final class MetadataEditor: ObservableObject {
    static let shared = MetadataEditor()
    @Published var editing: [SoundFile] = []
    @Published var failure: String?
}

extension AppStore {
    /// Writes the fields into each file and follows the ones that get a new name.
    @discardableResult
    func editMetadata(_ files: [SoundFile], changes: [String: String], renamesToUCS: Bool) async -> String? {
        guard canModifyLibraries, !changes.isEmpty || renamesToUCS,
              let json = try? JSONEncoder().encode(changes) else { return nil }
        let scopes = Set(files.map(\.folderId)).compactMap { activeScopes[$0] }
        let text = String(decoding: json, as: UTF8.self)
        let outcome = await backendWork.run(priority: .userInitiated) {
            let scoped = scopes.filter { $0.startAccessingSecurityScopedResource() }
            defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
            var updated: [Int: SoundFile] = [:]
            var problem: MetadataEditError?
            for file in files {
                guard ws_metadata_edit_v1(Int32(file.id), text, renamesToUCS ? 1 : 0) == 0 else {
                    problem = problem ?? .last()
                    continue
                }
                var row = WSResult()
                if ws_file_lookup_v1(Int32(file.id), &row) == 1 { updated[file.id] = SearchRequest.file(row) }
            }
            return (updated: updated, problem: problem)
        }
        guard let outcome, !isShuttingDown else { return nil }
        followFiles(moves: Dictionary(files.compactMap { file in outcome.updated[file.id].map { (file.path, $0.path) } },
                                      uniquingKeysWith: { $1 }).filter { $0.key != $0.value },
                    selected: selectedFile.flatMap { outcome.updated[$0.id] })
        refreshSearch()
        guard let problem = outcome.problem else { return nil }
        let count = String(localized: "Changed \(outcome.updated.count.formatted()) of \(files.count.formatted()) files.")
        return "\(count) \(problem.localizedDescription)"
    }

    /// Keeps favourites and the player on files that moved or changed on disk.
    func followFiles(moves: [String: String], selected: SoundFile?) {
        // Only update favourites still present: a user may toggle one while the
        // work runs. Missing references remain portable/user-owned state.
        for (oldPath, newPath) in moves where favouritePaths.contains(oldPath) {
            favouritePaths.remove(oldPath)
            favouritePaths.insert(newPath)
        }
        preferences.set(favouritePaths.sorted(), forKey: favouritesKey)
        if var current = selected, current.id == selectedFile?.id {
            if current.contentHash == selectedFile?.contentHash || current.path != selectedFile?.path {
                current.acousticGroupId = selectedFile?.acousticGroupId ?? 0
            }
            selectedFile = current
            PlayerController.shared.relocate(current)
        }
    }
}

struct MetadataView: View {
    let store: AppStore
    let files: [SoundFile]
    @Environment(\.dismiss) private var dismiss
    @State private var stored: DescriptiveMetadata?
    @State private var fields = DescriptiveMetadata()
    @State private var category = ""
    @State private var renames = false
    @State private var problem: String?

    private var isSeveral: Bool { files.count > 1 }
    private var ucsName: String? { files.count == 1 ? fields.ucsName(for: files[0].path) : nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Edit Metadata").font(.title2.bold())
            Group {
                if isSeveral {
                    Text("\(LocalizedText.count(files.count, .sounds)). Fields left empty stay as they are.")
                } else {
                    Text(verbatim: files.first?.name ?? "")
                }
            }
            .foregroundStyle(.secondary).lineLimit(2)
            if let problem {
                Text(problem).fixedSize(horizontal: false, vertical: true)
            } else {
                form.disabled(stored == nil)
                Text("This changes the original files. Their audio stays exactly the same.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isSeveral ? "Change Files" : "Change File", action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(stored == nil || !store.canModifyLibraries)
            }
        }
        .padding(20)
        .frame(width: 480)
        .task {
            guard !isSeveral, let path = files.first?.path else { stored = DescriptiveMetadata(); return }
            let result = await store.backendWork.run(priority: .userInitiated) { Result { try DescriptiveMetadata.read(path) } }
            switch result {
            case .success(let value)?:
                fields = value
                category = UCSCategory.all.first { $0.id == value.catId }?.category ?? ""
                stored = value
            case .failure(let error)?: problem = error.localizedDescription
            case nil: break
            }
        }
    }

    private var form: some View {
        Form {
            TextField("Description", text: $fields.description, axis: .vertical).lineLimit(2...4)
            TextField("FX name", text: $fields.fxName)
            Picker("UCS category", selection: $category) {
                Text(isSeveral ? "Leave as it is" : "None").tag("")
                ForEach(UCSCategory.groups, id: \.category) { Text(verbatim: $0.category).tag($0.category) }
            }
            .onChange(of: category) { _, new in
                let entries = UCSCategory.groups.first { $0.category == new }?.entries ?? []
                if !entries.contains(where: { $0.id == fields.catId }) { fields.catId = entries.first?.id ?? "" }
            }
            Picker("UCS subcategory", selection: $fields.catId) {
                if category.isEmpty { Text(verbatim: "–").tag(fields.catId) }
                ForEach(UCSCategory.groups.first { $0.category == category }?.entries ?? []) {
                    Text(verbatim: "\($0.subcategory) (\($0.id))").tag($0.id)
                }
            }
            .disabled(category.isEmpty)
            TextField("Keywords", text: $fields.keywords)
            TextField("Notes", text: $fields.notes)
            TextField("Library", text: $fields.library)
            TextField("Creator", text: $fields.creatorId)
            TextField("Source", text: $fields.sourceId)
            Toggle(isOn: Binding(get: { renames && (isSeveral || ucsName != nil) }, set: { renames = $0 })) {
                if isSeveral { Text("Rename the files with their Universal Category System names") }
                else if let ucsName { Text("Rename the file to \(ucsName)") }
                else { Text("Rename the file with its UCS name (needs a category)") }
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(!isSeveral && ucsName == nil)
        }
    }

    private func save() {
        guard let stored, let changes = try? fields.changes(from: stored) else { return }
        let renames = renames && (isSeveral || ucsName != nil)
        dismiss()
        Task { MetadataEditor.shared.failure = await store.editMetadata(files, changes: changes, renamesToUCS: renames) }
    }
}
