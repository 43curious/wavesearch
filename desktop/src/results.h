// The visible result list and the request that fills it.
#pragma once
#include "core.h"

#include <QAbstractListModel>
#include <atomic>
#include <QSet>
#include <QTimer>
#include <QUrl>

class Results : public QAbstractListModel {
    Q_OBJECT
    Q_PROPERTY(QString query READ query WRITE setQuery NOTIFY requestChanged)
    Q_PROPERTY(int folderId READ folderId WRITE setFolderId NOTIFY requestChanged)
    Q_PROPERTY(bool favouritesOnly READ favouritesOnly WRITE setFavouritesOnly NOTIFY requestChanged)
    Q_PROPERTY(QString exampleName READ exampleName NOTIFY requestChanged)
    Q_PROPERTY(bool searching READ searching NOTIFY searchingChanged)
    Q_PROPERTY(bool hasMore READ hasMore NOTIFY loaded)
    Q_PROPERTY(int count READ count NOTIFY loaded)
    Q_PROPERTY(QString error READ error NOTIFY loaded)
public:
    enum Role { IdRole = Qt::UserRole + 1, NameRole, FolderPathRole, DurationRole, FavouriteRole };
    explicit Results(QObject *parent = nullptr);
    ~Results() override;

    int rowCount(const QModelIndex &parent = {}) const override;
    QVariant data(const QModelIndex &index, int role) const override;
    QHash<int, QByteArray> roleNames() const override;
    bool canFetchMore(const QModelIndex &parent) const override;
    void fetchMore(const QModelIndex &parent) override;

    QString query() const { return query_; }
    int folderId() const { return folderId_; }
    bool favouritesOnly() const { return favouritesOnly_; }
    QString exampleName() const { return exampleName_; }
    bool searching() const { return searching_; }
    bool hasMore() const { return hasMore_; }
    int count() const { return int(files_.size()); }
    QString error() const { return error_; }
    const SoundFile *file(int row) const;
    SerialWorker &worker() { return worker_; }

    void setQuery(const QString &query);
    void setFolderId(int id);
    void setFavouritesOnly(bool on);
    void setFolders(const QVector<int> &ids); // browsing order without a selection
    void start(); // after the catalog opens
    void stop();  // before it closes

    Q_INVOKABLE void refresh();
    Q_INVOKABLE void findSimilar(int row);
    Q_INVOKABLE void searchByFile(const QUrl &file);
    Q_INVOKABLE void clearExample();
    Q_INVOKABLE void toggleFavourite(int row);
    Q_INVOKABLE void addTag(int row, const QString &tag);
    Q_INVOKABLE int rowOf(int fileId) const;

signals:
    void requestChanged();
    void searchingChanged();
    void loaded();
    void failed(const QString &message);

private:
    struct Page {
        QVector<SoundFile> files;
        bool hasMore = false;
        bool cancelled = false;
        QString error;
    };
    struct Request {
        QString text;
        int folder = -1;
        bool favourites = false;
        int exampleId = 0;
        QString examplePath;
        QVector<int> folders;
    };
    static Page runText(const core::Query &query, const Request &request, bool lexical);
    static Page runBrowse(const core::Query &query, const Request &request, const SoundFile *after);
    static Page runExample(const core::Query &query, const Request &request, const std::atomic<bool> &cancelled);
    void begin();
    void publish(quint64 id, Page page, bool append, bool final);
    void setSearching(bool on);
    void edit(int fileId, uint32_t kind, const QString &name, bool on);

    struct Active {
        core::Query query;
        std::atomic<bool> cancelled{false};
    };
    void cancel();

    QVector<SoundFile> files_;
    QSet<int> favourites_;
    QVector<int> folders_;
    QString query_;
    QString exampleName_;
    QString examplePath_;
    QString error_;
    int exampleId_ = 0;
    int folderId_ = -1;
    bool favouritesOnly_ = false;
    bool searching_ = false;
    bool hasMore_ = false;
    bool running_ = false;
    quint64 requestId_ = 0;
    std::shared_ptr<Active> active_;
    QTimer typing_;
    SerialWorker worker_; // last: drained before the state above goes away
};
