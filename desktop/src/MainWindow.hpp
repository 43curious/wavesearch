#pragma once

#include "CoreBridge.hpp"
#include "LibraryWorker.hpp"
#include "PreviewPlayer.hpp"
#include "ResultsModel.hpp"
#include "WaveformWidget.hpp"

#include <QComboBox>
#include <QFileSystemWatcher>
#include <QHash>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMainWindow>
#include <QPushButton>
#include <QTableView>
#include <QThread>

namespace ws::ui {

struct LibraryEntry {
    int id = 0;
    QString name;
    QString path;
    int fileCount = 0;
};

class MainWindow final : public QMainWindow {
    Q_OBJECT

public:
    explicit MainWindow(QWidget* parent = nullptr);
    ~MainWindow() override;

protected:
    bool eventFilter(QObject* watched, QEvent* event) override;
    void closeEvent(QCloseEvent* event) override;

private:
    void buildUi();
    void loadSettings();
    void saveSettings() const;
    void rebuildSidebar();
    void triggerSearch();
    void triggerSimilarSearch();
    void openSelectsDialog();
    void selectRow(int row, bool autoplay = false);
    void addLibraryFolder();
    void removeSelectedLibrary();
    void reindexSelectedLibrary(bool deep);
    void revealSelectedFile() const;
    void watchLibraries();

    QThread workerThread_;
    LibraryWorker* worker_ = nullptr;
    ResultsModel* resultsModel_ = nullptr;
    PreviewPlayer* player_ = nullptr;
    QFileSystemWatcher watcher_;

    QListWidget* sidebar_ = nullptr;
    QLineEdit* searchEdit_ = nullptr;
    QComboBox* categoryBox_ = nullptr;
    QTableView* resultsView_ = nullptr;
    WaveformWidget* waveform_ = nullptr;
    QLabel* titleLabel_ = nullptr;
    QLabel* timeLabel_ = nullptr;
    QLabel* statusLabel_ = nullptr;
    QPushButton* playButton_ = nullptr;
    QPushButton* loopButton_ = nullptr;

    QList<LibraryEntry> libraries_;
    int selectedFolderId_ = -1;
    bool favouritesFilter_ = false;
    int nextFolderId_ = 1;
    quint64 searchToken_ = 0;
    quint64 waveformToken_ = 0;
    std::optional<SoundFile> selectedFile_;
};

} // namespace ws::ui
