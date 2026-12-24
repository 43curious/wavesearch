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

uint64_t Engine::refinementGeneration() noexcept {
    return ws_refinement_generation();
}

std::string Engine::lastError() {
    const char* msg = ws_last_error_message();
    return msg ? std::string(msg) : std::string();
}

std::vector<float> Engine::spectrumColumn(const std::vector<const float*>& planes, uint32_t frames) {
    if (planes.empty() || planes.size() > 32 || frames == 0 || frames > 1024) return {};
    std::vector<float> bins(513, -100.0f);
    if (ws_spectrum_column_v1(planes.data(), static_cast<uint32_t>(planes.size()),
                              frames, bins.data(), static_cast<uint32_t>(bins.size())) != 0) {
        return {};
    }
    return bins;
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

ScanIssues Engine::scanIssues(int folderId) {
    ScanIssues issues;
    WSScanIssue raw{};
    raw.struct_size = sizeof(raw);
    while (ws_scan_issue_v1(folderId, static_cast<uint32_t>(issues.listed.size()), &raw) == 1) {
        issues.listed.push_back({safeFixedString(raw.path, sizeof(raw.path)), raw.is_directory != 0, raw.reason});
        issues.total = raw.total;
    }
    return issues;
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

SearchPage Engine::page(QueryHandle& query, const PageRequest& request) const {
    SearchPage page;
    if (!query) {
        page.error = "Invalid search request";
        return page;
    }
    WSSearchPage options{};
    options.struct_size = sizeof(options);
    options.version = WS_SEARCH_PAGE_VERSION;
    options.folder_id = request.folderId;
    options.flags = request.lexicalOnly ? WS_SEARCH_LEXICAL_ONLY : WS_SEARCH_HYBRID;
    options.scope = request.scope;
    options.sort = request.sort;
    options.descending = request.descending ? 1 : 0;
    options.offset = request.offset;
    std::vector<WSResult> raw(kPageSize);
    const int count = ws_search_page_v1(query.raw(), request.text.c_str(), &options, raw.data(), kPageSize);
    if (count == WS_QUERY_CANCELLED) {
        page.cancelled = true;
        return page;
    }
    if (count < 0) {
        assignError(&page.error, "Search failed");
        return page;
    }
    page.total = options.total;
    page.approximate = options.approximate != 0;
    page.files.reserve(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) page.files.push_back(fromRawResult(raw[static_cast<size_t>(i)]));
    return page;
}

SearchPage Engine::searchByExampleId(QueryHandle& query, int fileId, int folderId, int maxResults) const {
    SearchPage page;
    if (!query || fileId <= 0 || maxResults <= 0) {
        page.error = "Invalid example search request";
        return page;
    }
    std::vector<WSExampleResult> raw(static_cast<size_t>(maxResults));
    for (auto& item : raw) item.struct_size = sizeof(WSExampleResult);
    const int count = ws_search_by_example_id_v1(query.raw(), fileId, folderId, raw.data(), maxResults);
    if (count == WS_QUERY_CANCELLED) {
        page.cancelled = true;
        return page;
    }
    if (count == WS_EXAMPLE_NOT_ANALYZED) {
        page.notAnalyzed = true;
        return page;
    }
    if (count < 0) {
        assignError(&page.error, "Example search failed");
        return page;
    }
    page.files.reserve(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) {
        page.files.push_back(fromRawResult(raw[static_cast<size_t>(i)].result,
                                           raw[static_cast<size_t>(i)].acoustic_group_id));
    }
    return page;
}

SearchPage Engine::searchByExamplePath(QueryHandle& query, const std::string& path,
                                       int folderId, int maxResults) const {
    SearchPage page;
    if (!query || path.empty() || maxResults <= 0) {
        page.error = "Invalid example path request";
        return page;
    }
    std::vector<WSExampleResult> raw(static_cast<size_t>(maxResults));
    for (auto& item : raw) item.struct_size = sizeof(WSExampleResult);
    const int count = ws_search_by_example_v2(query.raw(), path.c_str(), folderId, raw.data(), maxResults);
    if (count == WS_QUERY_CANCELLED) {
        page.cancelled = true;
        return page;
    }
    if (count < 0) {
        assignError(&page.error, "Example path search failed");
        return page;
    }
    page.files.reserve(static_cast<size_t>(count));
    for (int i = 0; i < count; ++i) {
        page.files.push_back(fromRawResult(raw[static_cast<size_t>(i)].result,
                                           raw[static_cast<size_t>(i)].acoustic_group_id));
    }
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

bool Engine::setFavourite(const std::vector<int>& fileIds, bool enabled, std::string* errorOut) {
    if (ws_selects_edit_v2(fileIds.data(), static_cast<uint32_t>(fileIds.size()), WS_SELECTS_FAVOURITE, "", -1, -1, enabled ? 1 : 0) != 0) {
        assignError(errorOut, "Failed to update favourite");
        return false;
    }
    return true;
}

bool Engine::editTag(const std::vector<int>& fileIds, const std::string& tag, bool enabled, std::string* errorOut) {
    if (ws_selects_edit_v2(fileIds.data(), static_cast<uint32_t>(fileIds.size()), WS_SELECTS_TAG, tag.c_str(), -1, -1, enabled ? 1 : 0) != 0) {
        assignError(errorOut, "Failed to update tag");
        return false;
    }
    return true;
}

bool Engine::editCollection(const std::vector<int>& fileIds, const std::string& name, int64_t startMs, int64_t endMs,
                            bool enabled, std::string* errorOut) {
    if (ws_selects_edit_v2(fileIds.data(), static_cast<uint32_t>(fileIds.size()), WS_SELECTS_COLLECTION, name.c_str(), startMs, endMs, enabled ? 1 : 0) != 0) {
        assignError(errorOut, "Failed to update collection");
        return false;
    }
    return true;
}

bool Engine::renameSelects(uint32_t kind, const std::string& oldName, const std::string& newName,
                           std::string* errorOut) {
    if (ws_selects_rename_v1(kind, oldName.c_str(), newName.c_str()) != 0) {
        assignError(errorOut, "Failed to rename tag or collection");
        return false;
    }
    return true;
}

namespace {
std::optional<std::string> takeText(char* text, std::string* errorOut, const char* fallback) {
    if (!text) {
        assignError(errorOut, fallback);
        return std::nullopt;
    }
    std::string copy(text);
    ws_selects_json_free_v1(text);
    return copy;
}
} // namespace

std::optional<std::string> Engine::readMetadata(const std::string& path, std::string* errorOut) {
    return takeText(ws_metadata_read_v1(path.c_str()), errorOut, "Failed to read metadata");
}

std::optional<std::string> Engine::channelNames(const std::string& path) {
    return takeText(ws_channel_names_v1(path.c_str()), nullptr, "");
}

std::optional<std::string> Engine::ucsName(const std::string& path, const std::string& json) {
    return takeText(ws_metadata_ucs_name_v1(path.c_str(), json.c_str()), nullptr, "");
}

std::optional<uint32_t> Engine::syncSharedTags(int folderId, const std::string& path, std::string* errorOut) {
    WSSharedTagsReport report{};
    report.struct_size = sizeof(report);
    if (ws_shared_tags_sync_v1(folderId, path.c_str(), &report) == 0) return report.received;
    assignError(errorOut, "Failed to share tags");
    return std::nullopt;
}

bool Engine::editMetadata(int fileId, const std::string& json, bool renameToUcs, std::string* errorOut) {
    if (ws_metadata_edit_v1(fileId, json.c_str(), renameToUcs ? 1 : 0) == 0) return true;
    assignError(errorOut, "Failed to edit metadata");
    return false;
}

std::optional<std::string> Engine::timelineScript(uint32_t editor, const std::vector<TimelineClip>& clips, std::string* errorOut) {
    std::vector<WSTimelineClip> raw;
    for (const auto& clip : clips) raw.push_back({clip.path.c_str(), clip.startSeconds, clip.endSeconds});
    return takeText(ws_timeline_script_v1(editor, raw.data(), static_cast<uint32_t>(raw.size())), errorOut, "Failed to write the timeline script");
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

bool Engine::hostAudioSetEnabled(bool enabled, std::string* errorOut) {
    if (ws_host_audio_set_enabled(enabled ? 1 : 0) != 0) {
        assignError(errorOut, "Failed to configure host audio refinement");
        return false;
    }
    return true;
}

std::optional<HostAudioItem> Engine::hostAudioNext(int folderId, int afterFileId,
                                                   std::string* errorOut) const {
    WSHostAudioItem raw{};
    raw.struct_size = sizeof(raw);
    const int status = ws_host_audio_next(folderId, afterFileId, &raw);
    if (status == 0) return std::nullopt;
    if (status != 1) {
        assignError(errorOut, "Host audio queue lookup failed");
        return std::nullopt;
    }
    std::string resolved = safeFixedString(raw.path, sizeof(raw.path));
    if (resolved.size() >= sizeof(raw.path) - 1) {
        if (auto full = fullPath(raw.file_id)) resolved = std::move(*full);
    }
    return HostAudioItem{raw.file_id, raw.needs, raw.content_hash, std::move(resolved)};
}

bool Engine::hostAudioPublishPcm(const HostAudioItem& item, const float* interleaved,
                                 int64_t frames, uint32_t channels, uint32_t sampleRate,
                                 uint64_t expectedGeneration, std::string* errorOut) {
    if (!interleaved || frames <= 0 || channels == 0 || sampleRate == 0) {
        if (errorOut) *errorOut = "Invalid host PCM contract";
        return false;
    }
    WSHostAudioSession* session = ws_host_audio_begin(
        item.fileId, item.contentHash, item.needs, frames, channels, sampleRate);
    if (!session) {
        assignError(errorOut, "Failed to begin host audio session");
        return false;
    }
    constexpr int64_t kChunkFrames = 32768;
    int64_t offset = 0;
    while (offset < frames) {
        const int64_t chunk = (frames - offset > kChunkFrames) ? kChunkFrames : (frames - offset);
        if (ws_host_audio_push(session, interleaved + offset * channels, chunk) != 0) {
            assignError(errorOut, "Failed to push host audio PCM");
            ws_host_audio_cancel(session);
            return false;
        }
        offset += chunk;
    }
    if (ws_host_audio_finish(session, expectedGeneration) < 0) {
        assignError(errorOut, "Failed to finish host audio session");
        return false;
    }
    return true;
}

bool Engine::hostAudioFail(const HostAudioItem& item, const std::string& detail,
                           std::string* errorOut) {
    if (ws_host_audio_fail(item.fileId, item.contentHash, item.needs, detail.c_str()) != 0) {
        assignError(errorOut, "Failed to record host audio failure");
        return false;
    }
    return true;
}

bool Engine::flushAcousticGroups(std::string* errorOut) {
    if (ws_acoustic_flush_groups_v1() < 0) {
        assignError(errorOut, "Failed to flush acoustic groups");
        return false;
    }
    return true;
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
