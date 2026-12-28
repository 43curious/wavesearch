#pragma once

#include "wavesearch.h"

#include <cstdint>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace ws {

struct SoundFile {
    int fileId = 0;
    int folderId = 0;
    std::string path;
    std::string name;
    int durationMs = 0;
    int64_t contentHash = 0;
    int64_t acousticGroupId = 0;
};

struct FileMetadata {
    std::optional<uint32_t> channels;
    std::optional<uint32_t> sampleRate;
    std::optional<uint32_t> bitDepth;
    uint32_t encoding = 0;
    bool limited = false;
    int64_t contentHash = 0;
    int64_t fileSize = 0;
    int64_t mtimeNs = 0;
};

struct RefinementStatus {
    int64_t waveformReady = 0;
    int64_t waveformPending = 0;
    int64_t waveformFailed = 0;
    int64_t acousticReady = 0;
    int64_t acousticPending = 0;
    int64_t acousticFailed = 0;
    int64_t semanticReady = 0;
    int64_t semanticPending = 0;
    int64_t semanticFailed = 0;
    bool waveformWorkPending = false;
    bool semanticAvailable = false;
};

struct IntegrityReport {
    uint32_t checksRun = 0;
    uint32_t errorsFound = 0;
    uint32_t schemaVersion = 0;
};

struct CategoryFacet {
    std::string catId;
    std::string category;
    std::string subcategory;
    uint32_t fileCount = 0;
};

struct HostAudioItem {
    int fileId = 0;
    uint32_t needs = 0;
    int64_t contentHash = 0;
    std::string path;
};

/// A file or folder the last scan skipped because it could not be read.
struct ScanIssue {
    std::string path; // Relative to the library, '/' separated.
    bool isDirectory = false;
    uint32_t reason = 0; // WS_SCAN_ISSUE_*
};

struct ScanIssues {
    std::vector<ScanIssue> listed;
    uint32_t total = 0; // Long lists are shortened.
};

struct SearchPage {
    std::vector<SoundFile> files;
    bool cancelled = false;
    bool notAnalyzed = false;
    int64_t total = 0; // Every match, not only this page.
    bool approximate = false; // Nothing has the query's words; these are the closest matches.
    std::string error;
};

struct PageRequest {
    uint32_t scope = WS_PAGE_SEARCH;
    std::string text{}; // The query, or a tag or collection name.
    int folderId = -1;
    uint32_t sort = WS_SORT_RELEVANCE;
    bool descending = false;
    uint32_t offset = 0;
    bool lexicalOnly = false;
};

/// Owns a thread-safe request cancellation token. Safe to cancel from the UI
/// thread while a worker executes a search; destroy only after both finish.
class QueryHandle {
public:
    QueryHandle();
    ~QueryHandle();

    QueryHandle(const QueryHandle&) = delete;
    QueryHandle& operator=(const QueryHandle&) = delete;
    QueryHandle(QueryHandle&& other) noexcept;
    QueryHandle& operator=(QueryHandle&& other) noexcept;

    void cancel() noexcept;
    WSQueryRequest* raw() const noexcept { return handle_; }
    explicit operator bool() const noexcept { return handle_ != nullptr; }

private:
    WSQueryRequest* handle_ = nullptr;
};

struct TimelineClip {
    std::string path;
    double startSeconds = 0;
    double endSeconds = 0; // 0 plays the whole file.
};

/// RAII wrapper around WSEngine. Blocking methods must run off the UI
/// thread; drain all workers before closing or destroying the engine.
class Engine {
public:
    Engine() = default;
    ~Engine();

    Engine(const Engine&) = delete;
    Engine& operator=(const Engine&) = delete;
    Engine(Engine&& other) noexcept;
    Engine& operator=(Engine&& other) noexcept;

    static uint32_t abiVersion() noexcept;
    static uint64_t capabilities() noexcept;
    static bool coreDecodesPath(const std::string& path) noexcept;
    static uint64_t refinementGeneration() noexcept;
    static std::string lastError();

    /// A script that places the clips at the playhead of a WS_EDITOR_* editor.
    static std::optional<std::string> timelineScript(uint32_t editor, const std::vector<TimelineClip>& clips,
                                                     std::string* errorOut = nullptr);

    /// Descriptive metadata inside a WAV, as the JSON of `ws_metadata_read_v1`.
    static std::optional<std::string> readMetadata(const std::string& path, std::string* errorOut = nullptr);
    /// The Universal Category System name those fields give a file.
    static std::optional<std::string> ucsName(const std::string& path, const std::string& json);
    /// A JSON array with one name for each channel of a WAV; empty for other formats.
    static std::optional<std::string> channelNames(const std::string& path);
    /// Merges tags with everyone who shares the library folder. Returns how many changed here.
    std::optional<uint32_t> syncSharedTags(int folderId, const std::string& path, std::string* errorOut = nullptr);
    bool editMetadata(int fileId, const std::string& json, bool renameToUcs, std::string* errorOut = nullptr);

    /// Computes a 513-bin Hann-windowed spectrum column (dBFS in [-100, 0])
    /// from 1..32 planar Float32 channels of 1..1024 finite frames.
    static std::vector<float> spectrumColumn(const std::vector<const float*>& planes,
                                             uint32_t frames);

    bool open(const std::string& dbPath, std::string* errorOut = nullptr);
    void close() noexcept;
    bool isOpen() const noexcept { return open_; }

    bool indexFolder(int folderId, const std::string& rootPath, uint32_t flags,
                     std::string* errorOut = nullptr);
    bool indexSubtrees(int folderId, const std::string& rootPath,
                       const std::vector<std::string>& relativeDirs, uint32_t flags,
                       std::string* errorOut = nullptr);
    static bool cancelIndexing() noexcept;
    static bool cancelRefinement() noexcept;

    bool removeFolder(int folderId, std::string* errorOut = nullptr);
    int folderCount(int folderId) const;
    static ScanIssues scanIssues(int folderId);

    static constexpr int kPageSize = 200;
    SearchPage page(QueryHandle& query, const PageRequest& request) const;
    SearchPage searchByExampleId(QueryHandle& query, int fileId, int folderId = -1,
                                 int maxResults = 200) const;
    SearchPage searchByExamplePath(QueryHandle& query, const std::string& path,
                                   int folderId = -1, int maxResults = 200) const;

    std::optional<std::string> fullPath(int fileId) const;
    std::optional<FileMetadata> fileMetadata(int fileId) const;
    std::vector<CategoryFacet> categories(int folderId = -1) const;
    std::optional<RefinementStatus> refinementStatus() const;

    /// Each edit applies to every file, or to none.
    bool setFavourite(const std::vector<int>& fileIds, bool enabled, std::string* errorOut = nullptr);
    bool editTag(const std::vector<int>& fileIds, const std::string& tag, bool enabled, std::string* errorOut = nullptr);
    bool editCollection(const std::vector<int>& fileIds, const std::string& name, int64_t startMs, int64_t endMs,
                        bool enabled, std::string* errorOut = nullptr);
    bool renameSelects(uint32_t kind, const std::string& oldName, const std::string& newName,
                       std::string* errorOut = nullptr);
    std::optional<std::string> exportSelectsJson(std::string* errorOut = nullptr) const;
    bool importSelectsJson(const std::string& json, std::string* errorOut = nullptr);

    // Host-decoded compressed audio refinement bridge (`ws_host_audio_*`).
    bool hostAudioSetEnabled(bool enabled, std::string* errorOut = nullptr);
    std::optional<HostAudioItem> hostAudioNext(int folderId, int afterFileId,
                                               std::string* errorOut = nullptr) const;
    bool hostAudioPublishPcm(const HostAudioItem& item, const float* interleaved,
                             int64_t frames, uint32_t channels, uint32_t sampleRate,
                             uint64_t expectedGeneration, std::string* errorOut = nullptr);
    bool hostAudioFail(const HostAudioItem& item, const std::string& detail,
                       std::string* errorOut = nullptr);
    bool flushAcousticGroups(std::string* errorOut = nullptr);

    bool backupCreate(const std::string& destination, std::string* errorOut = nullptr);
    bool backupRestore(const std::string& source, std::string* errorOut = nullptr);
    std::optional<IntegrityReport> integrityCheck(bool full = false, std::string* errorOut = nullptr) const;

private:
    SoundFile fromRawResult(const WSResult& raw, int64_t groupId = 0) const;

    WSEngine* engine_ = nullptr;
    bool open_ = false;
};

} // namespace ws
