// Native recursive directory watching: inotify on Linux and
// ReadDirectoryChangesW on Windows. Events are only invalidation hints; the core
// rescans what they name.
#pragma once
#include <QString>
#include <functional>
#include <memory>

namespace ws::ui {

struct WatchEvent {
    QString directory; // absolute, '/' separated; empty means "rescan everything"
};

class DirectoryWatcher {
public:
    using Callback = std::function<void(const WatchEvent &)>; // runs on a watcher thread
    virtual ~DirectoryWatcher() = default;                    // drains the callback thread
    // Null, with *error set, when the platform cannot watch root.
    static std::unique_ptr<DirectoryWatcher> create(const QString &root, Callback callback, QString *error);
};

} // namespace ws::ui
