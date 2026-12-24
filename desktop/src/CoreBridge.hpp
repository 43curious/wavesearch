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
    bool hasMore = false;
    std::string error;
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

    SearchPage search(QueryHandle& query, const std::string& text, int folderId,
                      bool lexicalOnly = false, int maxResults = 500) const;
    SearchPage listFolderPage(QueryHandle& query, int folderId,
                              const std::string& afterName, int afterId,
                              int pageSize = 200) const;
    SearchPage listFavourites(QueryHandle& query, int folderId = -1,
                              int afterId = 0, int pageSize = 200) const;
    SearchPage listBySelects(QueryHandle& query, uint32_t kind, const std::string& name,
                             int folderId = -1, int afterId = 0, int pageSize = 200) const;
    SearchPage searchByExampleId(QueryHandle& query, int fileId, int folderId = -1,
                                 int maxResults = 200) const;
    SearchPage searchByExamplePath(QueryHandle& query, const std::string& path,
                                   int folderId = -1, int maxResults = 200) const;

    std::optional<std::string> fullPath(int fileId) const;
    std::optional<FileMetadata> fileMetadata(int fileId) const;
    std::vector<CategoryFacet> categories(int folderId = -1) const;
    std::optional<RefinementStatus> refinementStatus() const;

    bool setFavourite(int fileId, bool enabled, std::string* errorOut = nullptr);
    bool editTag(int fileId, const std::string& tag, bool enabled, std::string* errorOut = nullptr);
    bool editCollection(int fileId, const std::string& name, int64_t startMs, int64_t endMs,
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
