#include "CoreBridge.hpp"

#include <cstring>
#include <utility>

namespace ws {

namespace {

std::string safeFixedString(const char* buf, size_t maxLen) {
    size_t len = 0;
    while (len < maxLen && buf[len] != '\0') ++len;
    return std::string(buf, len);
}

void assignError(std::string* errorOut, const char* fallback) {
    if (!errorOut) return;
    const char* msg = ws_last_error_message();
    *errorOut = (msg && msg[0] != '\0') ? std::string(msg) : std::string(fallback);
}

} // namespace

QueryHandle::QueryHandle() : handle_(ws_query_create()) {}

QueryHandle::~QueryHandle() {
    if (handle_) ws_query_destroy(handle_);
}

QueryHandle::QueryHandle(QueryHandle&& other) noexcept
    : handle_(std::exchange(other.handle_, nullptr)) {}

QueryHandle& QueryHandle::operator=(QueryHandle&& other) noexcept {
    if (this != &other) {
        if (handle_) ws_query_destroy(handle_);
        handle_ = std::exchange(other.handle_, nullptr);
    }
    return *this;
}

void QueryHandle::cancel() noexcept {
    if (handle_) ws_query_cancel(handle_);
}

Engine::~Engine() {
    close();
}

Engine::Engine(Engine&& other) noexcept
    : engine_(std::exchange(other.engine_, nullptr)),
      open_(std::exchange(other.open_, false)) {}

Engine& Engine::operator=(Engine&& other) noexcept {
    if (this != &other) {
        close();
        engine_ = std::exchange(other.engine_, nullptr);
        open_ = std::exchange(other.open_, false);
    }
    return *this;
}

uint32_t Engine::abiVersion() noexcept {
    return ws_abi_version();
}

uint64_t Engine::capabilities() noexcept {
    return ws_capabilities();
}

bool Engine::coreDecodesPath(const std::string& path) noexcept {
    return ws_core_decodes_path(path.c_str()) != 0;
}

std::string Engine::lastError() {
    const char* msg = ws_last_error_message();
    return msg ? std::string(msg) : std::string();
}

bool Engine::open(const std::string& dbPath, std::string* errorOut) {
    if (ws_abi_version() != WS_ABI_VERSION) {
        if (errorOut) *errorOut = "Incompatible libwavesearch ABI version";
        return false;
    }
    close();
    engine_ = ws_engine_create_v1();
    if (!engine_) {
        assignError(errorOut, "Failed to allocate WaveSearch engine");
        return false;
    }
    if (ws_engine_open_v1(engine_, dbPath.c_str()) != 0) {
        assignError(errorOut, "Failed to open WaveSearch catalog");
        ws_engine_destroy_v1(engine_);
        engine_ = nullptr;
        return false;
    }
    open_ = true;
    return true;
}

void Engine::close() noexcept {
    if (engine_) {
        ws_engine_destroy_v1(engine_);
        engine_ = nullptr;
    }
    open_ = false;
}

bool Engine::indexFolder(int folderId, const std::string& rootPath, uint32_t flags,
                         std::string* errorOut) {
    if (ws_index_folder_ex(folderId, rootPath.c_str(), flags) != 0) {
        assignError(errorOut, "Indexing failed");
        return false;
    }
    return true;
}

bool Engine::indexSubtrees(int folderId, const std::string& rootPath,
                           const std::vector<std::string>& relativeDirs, uint32_t flags,
                           std::string* errorOut) {
    if (relativeDirs.empty()) {
        return indexFolder(folderId, rootPath, flags, errorOut);
    }
    std::vector<const char*> ptrs;
    ptrs.reserve(relativeDirs.size());
    for (const auto& dir : relativeDirs) ptrs.push_back(dir.c_str());
    if (ws_index_subtrees_v1(folderId, rootPath.c_str(), ptrs.data(),
                             static_cast<uint32_t>(ptrs.size()), flags) != 0) {
        assignError(errorOut, "Subtree rescan failed");
        return false;
    }
    return true;
}

bool Engine::cancelIndexing() noexcept {
    return ws_cancel_indexing() != 0;
}

bool Engine::cancelRefinement() noexcept {
    return ws_cancel_refinement() != 0;
}

bool Engine::removeFolder(int folderId, std::string* errorOut) {
    if (ws_remove_folder(folderId) != 0) {
        assignError(errorOut, "Failed to remove folder");
        return false;
    }
    return true;
}

int Engine::folderCount(int folderId) const {
    return ws_folder_count(folderId);
}

SoundFile Engine::fromRawResult(const WSResult& raw, int64_t groupId) const {
    SoundFile file;
    file.fileId = raw.file_id;
    file.folderId = raw.folder_id;
    file.path = safeFixedString(raw.path, sizeof(raw.path));
    if (file.path.size() >= sizeof(raw.path) - 1) {
        if (auto resolved = fullPath(raw.file_id)) {
            file.path = std::move(*resolved);
        }
    }
    file.name = safeFixedString(raw.name, sizeof(raw.name));
    file.durationMs = raw.duration_ms;
    file.contentHash = raw.content_hash;
    file.acousticGroupId = groupId;
    return file;
}

SearchPage Engine::search(QueryHandle& query, const std::string& text, int folderId,
                          bool lexicalOnly, int maxResults) const {
    SearchPage page;
    if (!query || maxResults <= 0) {
        page.error = "Invalid search request";
        return page;
    }
    std::vector<WSResult> raw(static_cast<size_t>(maxResults));
    const uint32_t flags = lexicalOnly ? WS_SEARCH_LEXICAL_ONLY : WS_SEARCH_HYBRID;
    const int count = ws_search_v2(query.raw(), text.c_str(), folderId,
                                   raw.data(), maxResults, flags);
    if (count == WS_QUERY_CANCELLED) {
        page.cancelled = true;
        return page;
    }
    if (count < 0) {
        assignError(&page.error, "Search failed");
        return page;
    }
    page.files.reserve(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) page.files.push_back(fromRawResult(raw[static_cast<size_t>(i)]));
    return page;
}

SearchPage Engine::listFolderPage(QueryHandle& query, int folderId,
                                  const std::string& afterName, int afterId,
                                  int pageSize) const {
    SearchPage page;
    if (!query || pageSize <= 0) {
        page.error = "Invalid page request";
        return page;
    }
    std::vector<WSResult> raw(static_cast<size_t>(pageSize) + 1);
    const char* cursorName = afterName.empty() ? nullptr : afterName.c_str();
    const int count = ws_list_folder_page_v2(query.raw(), folderId, cursorName, afterId,
                                             raw.data(), pageSize + 1);
    if (count == WS_QUERY_CANCELLED) {
        page.cancelled = true;
        return page;
    }
    if (count < 0) {
        assignError(&page.error, "Folder listing failed");
        return page;
    }
    page.hasMore = count > pageSize;
    const int emit = page.hasMore ? pageSize : count;
    page.files.reserve(static_cast<size_t>(emit));
    for (int i = 0; i < emit; ++i) page.files.push_back(fromRawResult(raw[static_cast<size_t>(i)]));
    return page;
}

SearchPage Engine::listFavourites(QueryHandle& query, int folderId,
                                  int afterId, int pageSize) const {
    SearchPage page;
    if (!query || pageSize <= 0) {
        page.error = "Invalid favourites request";
        return page;
    }
    std::vector<WSResult> raw(static_cast<size_t>(pageSize) + 1);
    const int count = ws_selects_list_v1(query.raw(), WS_SELECTS_FAVOURITE, "",
                                         folderId, afterId, raw.data(), pageSize + 1);
    if (count == WS_QUERY_CANCELLED) {
        page.cancelled = true;
        return page;
    }
    if (count < 0) {
        assignError(&page.error, "Favourites listing failed");
        return page;
    }
    page.hasMore = count > pageSize;
    const int emit = page.hasMore ? pageSize : count;
    page.files.reserve(static_cast<size_t>(emit));
    for (int i = 0; i < emit; ++i) page.files.push_back(fromRawResult(raw[static_cast<size_t>(i)]));
    return page;
}

std::optional<std::string> Engine::fullPath(int fileId) const {
    uint64_t required = 0;
    const int probe = ws_file_path_v1(fileId, nullptr, 0, &required);
    if (probe != -2 || required <= 1 || required > 64 * 1024) return std::nullopt;
    std::string buffer(static_cast<size_t>(required), '\0');
    if (ws_file_path_v1(fileId, buffer.data(), required, &required) != 1) return std::nullopt;
    buffer.resize(static_cast<size_t>(required) - 1);
    return buffer;
}

std::optional<FileMetadata> Engine::fileMetadata(int fileId) const {
    WSFileMetadata raw{};
    raw.struct_size = sizeof(raw);
    if (ws_file_metadata_v1(fileId, &raw) != 1) return std::nullopt;
    FileMetadata meta;
    if (raw.known_fields & WS_FILE_METADATA_CHANNELS) meta.channels = raw.channels;
    if (raw.known_fields & WS_FILE_METADATA_SAMPLE_RATE) meta.sampleRate = raw.sample_rate;
    if (raw.known_fields & WS_FILE_METADATA_BIT_DEPTH) meta.bitDepth = raw.bit_depth;
    meta.encoding = raw.encoding;
    meta.limited = (raw.flags & WS_FILE_METADATA_LIMITED) != 0;
    meta.contentHash = raw.content_hash;
    meta.fileSize = raw.file_size;
    meta.mtimeNs = raw.mtime_ns;
    return meta;
}

std::vector<CategoryFacet> Engine::categories(int folderId) const {
    std::vector<WSCategory> raw(753);
    for (auto& entry : raw) entry.struct_size = sizeof(WSCategory);
    const int count = ws_category_list_v1(folderId, raw.data(), static_cast<int>(raw.size()));
    std::vector<CategoryFacet> out;
    if (count <= 0) return out;
    out.reserve(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) {
        const auto& c = raw[static_cast<size_t>(i)];
        out.push_back(CategoryFacet{
            safeFixedString(c.cat_id, sizeof(c.cat_id)),
            safeFixedString(c.category, sizeof(c.category)),
            safeFixedString(c.subcategory, sizeof(c.subcategory)),
            c.file_count,
        });
    }
    return out;
}

std::optional<RefinementStatus> Engine::refinementStatus() const {
    WSRefinementStatus raw{};
    raw.struct_size = sizeof(raw);
    if (ws_refinement_status_v1(&raw) != 0) return std::nullopt;
    return RefinementStatus{
        raw.waveform_ready,
        raw.waveform_pending,
        raw.waveform_failed,
        raw.acoustic_ready,
        raw.acoustic_pending,
        raw.acoustic_failed,
        raw.semantic_ready,
        raw.semantic_pending,
        raw.semantic_failed,
        raw.waveform_work_pending != 0,
        raw.semantic_available != 0,
    };
}

bool Engine::setFavourite(int fileId, bool enabled, std::string* errorOut) {
    if (ws_selects_edit_v1(fileId, WS_SELECTS_FAVOURITE, "", -1, -1, enabled ? 1 : 0) != 0) {
        assignError(errorOut, "Failed to update favourite");
        return false;
    }
    return true;
}

std::optional<std::string> Engine::exportSelectsJson(std::string* errorOut) const {
    char* json = ws_selects_export_v1();
    if (!json) {
        assignError(errorOut, "Failed to export selects JSON");
        return std::nullopt;
    }
    std::string copy(json);
    ws_selects_json_free_v1(json);
    return copy;
}

bool Engine::importSelectsJson(const std::string& json, std::string* errorOut) {
    WSSelectsImportReport report{};
    report.struct_size = sizeof(report);
    if (ws_selects_import_v1(json.data(), static_cast<uint64_t>(json.size()), &report) != 0) {
        assignError(errorOut, "Failed to import selects JSON");
        return false;
    }
    return true;
}

std::vector<float> Engine::waveformPreview(const std::string& path, int numPoints) const {
    if (numPoints <= 0) return {};
    std::vector<float> samples(static_cast<size_t>(numPoints), 0.0f);
    if (ws_waveform(path.c_str(), samples.data(), numPoints) != 0) return {};
    return samples;
}

bool Engine::backupCreate(const std::string& destination, std::string* errorOut) {
    if (ws_backup_create(destination.c_str()) != 0) {
        assignError(errorOut, "Backup creation failed");
        return false;
    }
    return true;
}

bool Engine::backupRestore(const std::string& source, std::string* errorOut) {
    if (ws_backup_restore(source.c_str()) != 0) {
        assignError(errorOut, "Backup restore failed");
        return false;
    }
    return true;
}

std::optional<IntegrityReport> Engine::integrityCheck(bool full, std::string* errorOut) const {
    WSIntegrityReport raw{};
    raw.struct_size = sizeof(raw);
    if (ws_integrity_check(full ? WS_INTEGRITY_FULL : 0u, &raw) != 0) {
        assignError(errorOut, "Integrity check failed");
        return std::nullopt;
    }
    return IntegrityReport{raw.checks_run, raw.errors_found, raw.schema_version};
}

} // namespace ws
