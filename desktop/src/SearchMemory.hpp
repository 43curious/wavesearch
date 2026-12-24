#pragma once

#include <QList>
#include <QObject>
#include <QSettings>
#include <QStringList>
#include <QTimer>
#include <functional>

namespace ws::ui {

struct SavedSearch {
    QString query;
    int folderId = -1; // Every library.
    bool operator==(const SavedSearch&) const = default;
};

/// Searches the user saved, and the latest ones that found something.
class SearchMemory final : public QObject {
public:
    static constexpr int kRecentLimit = 15;

    explicit SearchMemory(QSettings& settings, QObject* parent = nullptr);

    const QList<SavedSearch>& saved() const { return saved_; }
    const QStringList& recent() const { return recent_; }
    void toggle(const SavedSearch& search);
    /// Remembers a query once typing has paused and `isUseful` still holds.
    void settle(const QString& query, std::function<bool()> isUseful, int delayMs = 2'000);
    void clearRecent();

private:
    void remember(const QString& query);

    QSettings& settings_;
    QList<SavedSearch> saved_;
    QStringList recent_;
    QTimer settling_;
    std::function<void()> settled_;
};

} // namespace ws::ui
