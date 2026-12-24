#include "DirectoryWatcher.hpp"

#include <QCoreApplication>
#include <QDir>
#include <QDirIterator>
#include <QHash>
#include <thread>

#if defined(Q_OS_LINUX)
#include <cerrno>
#include <cstring>
#include <poll.h>
#include <sys/eventfd.h>
#include <sys/inotify.h>
#include <unistd.h>

namespace ws::ui {
namespace {
class InotifyWatcher final : public DirectoryWatcher {
public:
    explicit InotifyWatcher(Callback callback)
        : callback_(std::move(callback)), events_(inotify_init1(IN_CLOEXEC | IN_NONBLOCK)), stop_(eventfd(0, EFD_CLOEXEC)) {}

    ~InotifyWatcher() override
    {
        if (thread_.joinable()) {
            const uint64_t one = 1;
            [[maybe_unused]] const auto written = write(stop_, &one, sizeof(one));
            thread_.join();
        }
        if (events_ >= 0) close(events_);
        if (stop_ >= 0) close(stop_);
    }

    bool start(const QString &root, QString *error)
    {
        root_ = root;
        if (events_ < 0 || stop_ < 0 || !addTree(root)) {
            *error = errno == ENOSPC
                ? QCoreApplication::translate("Watcher", "The system limit for watched folders was reached (fs.inotify.max_user_watches)")
                : QString::fromLocal8Bit(std::strerror(errno));
            return false;
        }
        thread_ = std::thread([this] { run(); });
        return true;
    }

private:
    bool add(const QString &directory)
    {
        const int watch = inotify_add_watch(events_, QFile::encodeName(directory).constData(),
            IN_CLOSE_WRITE | IN_CREATE | IN_DELETE | IN_MOVED_FROM | IN_MOVED_TO | IN_DELETE_SELF | IN_MOVE_SELF | IN_ONLYDIR | IN_DONT_FOLLOW);
        if (watch < 0) return errno == ENOENT || errno == EACCES; // Vanished or unreadable folders are not ours to watch.
        directories_.insert(watch, directory);
        return true;
    }

    bool addTree(const QString &root)
    {
        if (!add(root)) return false;
        QDirIterator walk(root, QDir::Dirs | QDir::Hidden | QDir::NoDotAndDotDot | QDir::NoSymLinks, QDirIterator::Subdirectories);
        while (walk.hasNext())
            if (!add(walk.next())) return false;
        return true;
    }

    void run()
    {
        alignas(inotify_event) char buffer[64 * 1024];
        pollfd sources[] = {{events_, POLLIN, 0}, {stop_, POLLIN, 0}};
        while (true) {
            if (poll(sources, 2, -1) < 0 && errno != EINTR) return;
            if (sources[1].revents) return;
            const ssize_t length = read(events_, buffer, sizeof(buffer));
            for (ssize_t offset = 0; offset < length;) {
                const auto *event = reinterpret_cast<const inotify_event *>(buffer + offset);
                offset += ssize_t(sizeof(inotify_event) + event->len);
                handle(*event);
            }
        }
    }

    void handle(const inotify_event &event)
    {
        if (event.mask & IN_Q_OVERFLOW) return callback_({});
        const QString directory = directories_.value(event.wd);
        if (event.mask & IN_IGNORED) {
            directories_.remove(event.wd);
            return;
        }
        if (directory.isEmpty()) return;
        if (event.mask & (IN_DELETE_SELF | IN_MOVE_SELF)) {
            // A child's own parent already reports it. Only the root has none.
            if (directory == root_) callback_({});
            return;
        }
        // Files can land in a new folder before its watch exists, so rescanning
        // the parent below covers that gap.
        if (event.mask & IN_ISDIR && event.mask & (IN_CREATE | IN_MOVED_TO)
            && !addTree(directory + u'/' + QFile::decodeName(event.name))) callback_({});
        callback_({directory});
    }

    Callback callback_;
    QString root_;
    int events_;
    int stop_;
    QHash<int, QString> directories_; // watcher thread only, once started
    std::thread thread_;
};
} // namespace

std::unique_ptr<DirectoryWatcher> DirectoryWatcher::create(const QString &root, Callback callback, QString *error)
{
    auto watcher = std::make_unique<InotifyWatcher>(std::move(callback));
    if (!watcher->start(QDir::cleanPath(root), error)) return nullptr;
    return watcher;
}

} // namespace ws::ui

#elif defined(Q_OS_WIN)
#include <qt_windows.h>

namespace ws::ui {
namespace {
class Win32Watcher final : public DirectoryWatcher {
public:
    explicit Win32Watcher(Callback callback) : callback_(std::move(callback)) {}

    ~Win32Watcher() override
    {
        if (thread_.joinable()) {
            SetEvent(stop_);
            thread_.join();
        }
        if (directory_ != INVALID_HANDLE_VALUE) CloseHandle(directory_);
        if (stop_) CloseHandle(stop_);
        if (changed_) CloseHandle(changed_);
    }

    bool start(const QString &root, QString *error)
    {
        root_ = root;
        stop_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        changed_ = CreateEventW(nullptr, TRUE, FALSE, nullptr);
        // Sharing delete access keeps the library movable and its drive ejectable.
        directory_ = CreateFileW(reinterpret_cast<const wchar_t *>(QDir::toNativeSeparators(root).utf16()), FILE_LIST_DIRECTORY,
                                 FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr, OPEN_EXISTING,
                                 FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OVERLAPPED, nullptr);
        if (!stop_ || !changed_ || directory_ == INVALID_HANDLE_VALUE || !request()) {
            *error = qt_error_string(int(GetLastError()));
            return false;
        }
        thread_ = std::thread([this] { run(); });
        return true;
    }

private:
    bool request()
    {
        overlapped_ = {};
        overlapped_.hEvent = changed_;
        ResetEvent(changed_);
        return ReadDirectoryChangesW(directory_, buffer_, sizeof(buffer_), TRUE,
            FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_DIR_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE | FILE_NOTIFY_CHANGE_SIZE,
            nullptr, &overlapped_, nullptr);
    }

    void run()
    {
        const HANDLE sources[] = {stop_, changed_};
        while (true) {
            const DWORD signalled = WaitForMultipleObjects(2, sources, FALSE, INFINITE);
            DWORD length = 0;
            if (signalled != WAIT_OBJECT_0 + 1) {
                // The kernel writes into buffer_ until the cancellation completes.
                CancelIoEx(directory_, &overlapped_);
                GetOverlappedResult(directory_, &overlapped_, &length, TRUE);
                return;
            }
            const bool complete = GetOverlappedResult(directory_, &overlapped_, &length, FALSE);
            if (!complete || length == 0) callback_({}); // Lost events, or the root is gone.
            else deliver();
            if (!request()) {
                callback_({});
                return;
            }
        }
    }

    void deliver()
    {
        const char *cursor = buffer_;
        while (true) {
            const auto *entry = reinterpret_cast<const FILE_NOTIFY_INFORMATION *>(cursor);
            const QString relative = QDir::fromNativeSeparators(
                QString::fromWCharArray(entry->FileName, entry->FileNameLength / sizeof(wchar_t)));
            const qsizetype slash = relative.lastIndexOf(u'/');
            callback_({slash < 0 ? root_ : root_ + u'/' + relative.left(slash)});
            if (entry->NextEntryOffset == 0) return;
            cursor += entry->NextEntryOffset;
        }
    }

    Callback callback_;
    QString root_;
    HANDLE directory_ = INVALID_HANDLE_VALUE;
    HANDLE stop_ = nullptr;
    HANDLE changed_ = nullptr;
    OVERLAPPED overlapped_{};
    alignas(DWORD) char buffer_[64 * 1024];
    std::thread thread_;
};
} // namespace

std::unique_ptr<DirectoryWatcher> DirectoryWatcher::create(const QString &root, Callback callback, QString *error)
{
    auto watcher = std::make_unique<Win32Watcher>(std::move(callback));
    if (!watcher->start(QDir::cleanPath(root), error)) return nullptr;
    return watcher;
}

} // namespace ws::ui

#else
// macOS has its own app; this build exists there only for development.
namespace ws::ui {
std::unique_ptr<DirectoryWatcher> DirectoryWatcher::create(const QString &, Callback, QString *error)
{
    *error = QCoreApplication::translate("Watcher", "Folder watching is not available on this system");
    return nullptr;
}
} // namespace ws::ui
#endif
