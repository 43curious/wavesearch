#include "SearchMemory.hpp"

namespace ws::ui {

SearchMemory::SearchMemory(QSettings& settings, QObject* parent) : QObject(parent), settings_(settings) {
    recent_ = settings_.value(QStringLiteral("recentSearches")).toStringList();
    const int count = settings_.beginReadArray(QStringLiteral("savedSearches"));
    for (int i = 0; i < count; ++i) {
        settings_.setArrayIndex(i);
        saved_.append({settings_.value(QStringLiteral("query")).toString(), settings_.value(QStringLiteral("library"), -1).toInt()});
    }
    settings_.endArray();
    settling_.setSingleShot(true);
    connect(&settling_, &QTimer::timeout, this, [this] { settled_(); });
}

void SearchMemory::toggle(const SavedSearch& search) {
    if (!saved_.removeOne(search)) saved_.append(search);
    settings_.remove(QStringLiteral("savedSearches"));
    settings_.beginWriteArray(QStringLiteral("savedSearches"), static_cast<int>(saved_.size()));
    for (int i = 0; i < saved_.size(); ++i) {
        settings_.setArrayIndex(i);
        settings_.setValue(QStringLiteral("query"), saved_[i].query);
        settings_.setValue(QStringLiteral("library"), saved_[i].folderId);
    }
    settings_.endArray();
}

void SearchMemory::settle(const QString& query, std::function<bool()> isUseful, int delayMs) {
    settling_.stop();
    if (query.isEmpty()) return;
    settled_ = [this, query, isUseful = std::move(isUseful)] {
        if (isUseful()) remember(query);
    };
    settling_.start(delayMs);
}

void SearchMemory::remember(const QString& query) {
    // A pause in the middle of typing leaves the beginning of this query.
    if (!recent_.isEmpty() && query.startsWith(recent_.first())) recent_.removeFirst();
    recent_.removeAll(query);
    recent_.prepend(query);
    recent_ = recent_.mid(0, kRecentLimit);
    settings_.setValue(QStringLiteral("recentSearches"), recent_);
}

void SearchMemory::clearRecent() {
    settling_.stop();
    recent_.clear();
    settings_.remove(QStringLiteral("recentSearches"));
}

} // namespace ws::ui
