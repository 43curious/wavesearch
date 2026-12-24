#include "LibraryMonitor.hpp"

#include <QDir>
#include <QFileInfo>
#include <QStorageInfo>

namespace ws::ui {

namespace {
constexpr int kMaxSubtrees = 64; // Beyond this one complete walk is cheaper.

/// An unplugged drive can leave an empty mount directory behind. Scanning that
/// would drop the whole library, so the mount point has to match as well.
bool isMissing(const LibraryEntry& library) {
    return !QFileInfo(library.path).isDir() ||
           (!library.volume.isEmpty() && QStorageInfo(library.path).rootPath() != library.volume);
}

bool contains(const QString& outer, const QString& inner) {
#ifdef Q_OS_WIN
    constexpr auto sensitivity = Qt::CaseInsensitive;
#else
    constexpr auto sensitivity = Qt::CaseSensitive;
#endif
    return outer.compare(inner, sensitivity) == 0 ||
           inner.startsWith(outer.endsWith(u'/') ? outer : outer + u'/', sensitivity);
}
} // namespace

bool foldersOverlap(const QString& a, const QString& b) {
    return contains(a, b) || contains(b, a);
}

LibraryMonitor::LibraryMonitor(QObject* parent) : QObject(parent) {
    settle_.setSingleShot(true);
    connect(&settle_, &QTimer::timeout, this, &LibraryMonitor::flush);
    availability_.setInterval(5000);
    connect(&availability_, &QTimer::timeout, this, &LibraryMonitor::refreshAvailability);
}

void LibraryMonitor::setLibraries(const QList<LibraryEntry>& libraries) {
    libraries_.clear();
    for (const auto& library : libraries) libraries_.insert(library.id, library);
    std::erase_if(watchers_, [&](const auto& watcher) { return !libraries_.contains(watcher.first); });
    pending_.removeIf([&](const auto& pending) { return !libraries_.contains(pending.key()); });
    available_.removeIf([&](int id) { return !libraries_.contains(id); });
    refreshAvailability();
    availability_.start();
}

void LibraryMonitor::stop() {
    settle_.stop();
    availability_.stop();
    watchers_.clear(); // Joins callback threads.
    pending_.clear();
    available_.clear();
}

void LibraryMonitor::setScanning(bool scanning) {
    scanning_ = scanning;
    if (!scanning_ && !pending_.isEmpty() && !settle_.isActive()) settle_.start(2000);
}

void LibraryMonitor::requestFullScan(int id) {
    if (!libraries_.contains(id)) return;
    pending_[id].full = true;
    flush();
}

void LibraryMonitor::refreshAvailability() {
    bool changed = false;
    for (const auto& library : std::as_const(libraries_)) {
        const int id = library.id;
        const bool present = !isMissing(library);
        if (present == available_.contains(id)) continue;
        changed = true;
        if (!present) {
            available_.remove(id);
            watchers_.erase(id);
            pending_.remove(id);
            continue;
        }
        available_.insert(id);
        QString error;
        const QString root = library.path;
        auto watcher = DirectoryWatcher::create(root, [this, id, root](const WatchEvent& event) {
            const QString relative = event.directory.isEmpty() ? QString() : QDir(root).relativeFilePath(event.directory);
            QMetaObject::invokeMethod(this, [this, id, relative] { enqueue(id, relative); });
        }, &error);
        if (watcher) watchers_[id] = std::move(watcher);
        else emit watchFailed(error);
        pending_[id].full = true; // Catch up on changes made while closed or unplugged.
        if (!settle_.isActive()) settle_.start(0);
    }
    if (changed) emit availabilityChanged();
}

void LibraryMonitor::enqueue(int id, const QString& directory) {
    if (!available_.contains(id)) return;
    // Shared tags, which hold no sounds.
    if (directory == u".wavesearch" || directory.startsWith(u".wavesearch/")) return;
    Pending& pending = pending_[id];
    // Root-level changes and ambiguous events need the complete walk.
    if (directory.isEmpty() || directory == u"." || directory.startsWith(u"..") ||
        pending.directories.size() >= kMaxSubtrees) pending.full = true;
    else pending.directories.insert(directory);
    if (!settle_.isActive()) settle_.start(2000); // Steady writes must not postpone it.
}

void LibraryMonitor::flush() {
    if (scanning_) return; // setScanning(false) comes back here.
    const auto work = std::exchange(pending_, {});
    for (auto it = work.cbegin(); it != work.cend(); ++it) {
        if (!libraries_.contains(it.key()) || isMissing(libraries_[it.key()])) continue;
        emit rescanNeeded(it.key(), it->full ? QStringList() : QStringList(it->directories.cbegin(), it->directories.cend()));
    }
}

} // namespace ws::ui
