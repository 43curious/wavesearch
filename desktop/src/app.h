// Owns the catalog lifecycle and everything the interface binds to.
#pragma once
#include "library.h"
#include "player.h"
#include "refinement.h"
#include "results.h"

#include <QSettings>

class App : public QObject {
    Q_OBJECT
    Q_PROPERTY(Library *library READ library CONSTANT)
    Q_PROPERTY(Results *results READ results CONSTANT)
    Q_PROPERTY(Player *player READ player CONSTANT)
    Q_PROPERTY(QString version READ version CONSTANT)
    Q_PROPERTY(QString exportsFolder READ exportsFolder CONSTANT)
    Q_PROPERTY(bool copyToExports READ copyToExports WRITE setCopyToExports NOTIFY preferencesChanged)
    Q_PROPERTY(bool autoplay READ autoplay WRITE setAutoplay NOTIFY preferencesChanged)
    Q_PROPERTY(int refinementMode READ refinementMode WRITE setRefinementMode NOTIFY preferencesChanged)
    Q_PROPERTY(QString refinementTitle READ refinementTitle NOTIFY refinementChanged)
    Q_PROPERTY(QString refinementDetail READ refinementDetail NOTIFY refinementChanged)
    Q_PROPERTY(bool exporting READ exporting NOTIFY exportingChanged)
public:
    explicit App(const QString &dataDir);
    ~App() override;

    // False, with an explanation, when the catalog cannot be opened.
    bool open(QString *error);

    Library *library() { return &library_; }
    Results *results() { return &results_; }
    Player *player() { return &player_; }
    const RefinementStatus &refinementStatus() const { return status_; }
    QString version() const;
    QString exportsFolder() const;
    bool copyToExports() const { return settings_.value(QStringLiteral("copyToExports"), false).toBool(); }
    bool autoplay() const { return settings_.value(QStringLiteral("autoplay"), false).toBool(); }
    int refinementMode() const { return settings_.value(QStringLiteral("refinementMode"), int(WS_REFINEMENT_MODE_BALANCED)).toInt(); }
    QString refinementTitle() const;
    QString refinementDetail() const;
    bool exporting() const { return exportCancelled_ != nullptr; }

    void setCopyToExports(bool on);
    void setAutoplay(bool on);
    void setRefinementMode(int mode);

    // Ready receives a local path. Whole files stay in place unless copying is on.
    void prepareForEditor(const SoundFile &file, bool useRange, std::function<void(const QString &)> ready);

    Q_INVOKABLE void select(int row);
    Q_INVOKABLE void beginDrag(int row);
    Q_INVOKABLE void beginRangeDrag();
    Q_INVOKABLE void copyForEditor();
    Q_INVOKABLE void reveal();
    Q_INVOKABLE void openExports();
    Q_INVOKABLE void backUp(const QUrl &destination);
    Q_INVOKABLE void exportSelects(const QUrl &destination);
    Q_INVOKABLE void importSelects(const QUrl &source);

signals:
    void preferencesChanged();
    void refinementChanged();
    void exportingChanged();
    void notice(const QString &message);

protected:
    bool eventFilter(QObject *watched, QEvent *event) override;

private:
    void startDrag(const QString &path);
    void cancelExport();
    void catalogTask(std::function<QString()> work); // returns the notice to show

    const QString dataDir_;
    QSettings settings_;
    WSEngine *engine_ = nullptr;
    bool open_ = false;
    RefinementStatus status_;
    std::shared_ptr<std::atomic<bool>> exportCancelled_;
    SerialWorker catalogWorker_;
    SerialWorker exportWorker_;
    Library library_;
    Results results_;
    Player player_;
    Refinement refinement_;
};
