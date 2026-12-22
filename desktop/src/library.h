// The user's library folders: persistence, scans and live watching.
#pragma once
#include "core.h"
#include "watcher.h"

#include <QAbstractListModel>
#include <QMap>
#include <QSet>
#include <QSettings>
#include <QTimer>
#include <QUrl>

struct Folder {
    int id = 0;
    QString path;
    QString volume; // mount point when added; a different one means "unplugged"
    int count = 0;
    bool missing = false;
    bool scanning = false;
};

class Library : public QAbstractListModel {
    Q_OBJECT
    Q_PROPERTY(bool scanning READ scanning NOTIFY scanningChanged)
    Q_PROPERTY(QString watchProblem READ watchProblem NOTIFY watchProblemChanged)
public:
    enum Role { IdRole = Qt::UserRole + 1, NameRole, PathRole, CountRole, MissingRole, ScanningRole };
    Library(SerialWorker &worker, QSettings &settings, QObject *parent = nullptr);
    ~Library() override;

    int rowCount(const QModelIndex &parent = {}) const override;
    QVariant data(const QModelIndex &index, int role) const override;
    QHash<int, QByteArray> roleNames() const override;

    bool scanning() const { return active_ != 0; }
    QString watchProblem() const { return watchProblem_; }
    QVector<int> ids() const;
    QVector<int> available() const;
    void start(); // after the catalog opens
    void stop();  // before it closes

    Q_INVOKABLE bool add(const QUrl &folder);
    Q_INVOKABLE void remove(int id);
    Q_INVOKABLE void rescan(int id);

signals:
    void scanningChanged();
    void catalogChanged();
    void foldersChanged();
    void watchProblemChanged();
    void failed(const QString &message);

private:
    struct Pending {
        bool full = false;
        QSet<QString> directories;
    };
    int row(int id) const;
    void save();
    void changed(int row);
    void refreshAvailability();
    void enqueue(int id, const QString &directory);
    void scanNext();
    void watch(const Folder &folder);

    SerialWorker &worker_;
    QSettings &settings_;
    QVector<Folder> folders_;
    QMap<int, Pending> pending_;
    std::map<int, std::unique_ptr<DirectoryWatcher>> watchers_;
    QTimer settle_;
    QTimer availability_;
    int active_ = 0; // folder being scanned
    int lastScanned_ = 0;
    bool running_ = false;
    QString watchProblem_;
};
