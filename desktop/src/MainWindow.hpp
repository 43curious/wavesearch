#pragma once

#include "AudioExporter.hpp"
#include "LibraryMonitor.hpp"
#include "LibraryWorker.hpp"
#include "ModelInstaller.hpp"
#include "PreviewPlayer.hpp"
#include "Refinement.hpp"
#include "ResultsModel.hpp"
#include "SearchMemory.hpp"
#include "SelectsDialog.hpp"
#include "TimelineInserter.hpp"
#include "WaveformWidget.hpp"

#include <QComboBox>
#include <QDoubleSpinBox>
#include <QLabel>
#include <QLineEdit>
#include <QListWidget>
#include <QMainWindow>
#include <QPointer>
#include <QPushButton>
#include <QSettings>
#include <QTableView>
#include <QThread>
#include <QTimer>
#include <QSet>
#include <optional>

namespace ws::ui {

class MainWindow final : public QMainWindow {
    Q_OBJECT

public:
    /// Everything the app keeps lives in `dataDir`.
    explicit MainWindow(const QString& dataDir, QWidget* parent = nullptr);
    ~MainWindow() override;

    /// False, with an explanation, when the folder is missing or overlaps a library.
    bool addLibrary(const QString& path, QString* problem = nullptr);

protected:
    bool eventFilter(QObject* watched, QEvent* event) override;
    void closeEvent(QCloseEvent* event) override;

private:
    friend class SelfCheck;

    /// Queues work on the catalog thread.
    template <typename Work>
    void onWorker(Work work) {
        QMetaObject::invokeMethod(worker_, [worker = worker_, task = std::move(work)] { task(*worker); });
    }

    void buildUi();
    void buildMenus();
    QWidget* buildSidebar();
    QWidget* buildWorkspace();
    void connectWorker();
    void loadSettings();
    void saveSettings();
    void rebuildSidebar();
    void startScan(int folderId, const QStringList& directories, bool deep);
    void browse(BrowseRequest request);
    void browseMore();
    void sortByColumn(int column);
    void showSortIndicator();
    void triggerSearch();
    void triggerSimilarSearch();
    void fillSearchMenu(QMenu* menu);
    void runSearch(const SavedSearch& search);
    void openSelectsDialog();
    void selectRow(int row, bool autoplay = false);
    void toggleFavourite();
    void exportSelection();
    void editMetadata();
    void showMetadataDialog(const std::vector<SoundFile>& sounds, const QJsonObject& stored);
    void applyMetadata(const std::vector<int>& ids, const QJsonObject& changes, bool renameToUcs);
    void insertInTimeline(const TimelineEditor& editor);
    /// The selected rows in list order, or the sound in the player.
    std::vector<SoundFile> selection() const;
    std::vector<int> selectedIds() const;
    void addLibraryFolder();
    void removeSelectedLibrary();
    void showSkippedFiles(int folderId);
    void reindexSelectedLibrary(bool deep);
    void setSharesTags(int folderId, bool shares);
    void syncSharedTags();
    void revealSelectedFile() const;
    void restoreBackup(const QString& source);
    void showAnalysis(const AnalysisStatus& status);
    void updateFavouriteButton();
    void openSemanticDialog();
    void installSemanticModel();

    const QString dataDir_;
    QSettings settings_;
    QThread workerThread_;
    LibraryWorker* worker_ = nullptr;
    LibraryMonitor* monitor_ = nullptr;
    Refinement* refinement_ = nullptr;
    ModelInstaller* installer_ = nullptr;
    PreviewPlayer* player_ = nullptr;
    TimelineInserter* inserter_ = nullptr;
    AudioExporter* exporter_ = nullptr;
    QAction* exportAction_ = nullptr;
    SearchMemory* searches_ = nullptr;
    QTimer sharedTagsTimer_; // Other people's changes arrive only when something looks for them.
    QSet<int> sharedTagsQueued_;
    QString sharedTagsProblem_;
    QAction* metadataAction_ = nullptr;
    std::vector<SoundFile> metadataSounds_; // Waiting for their stored fields.
    QList<QAction*> insertActions_; // One for each installed editor.
    ResultsModel* resultsModel_ = nullptr;

    QListWidget* sidebar_ = nullptr;
    QLineEdit* searchEdit_ = nullptr;
    QComboBox* categoryBox_ = nullptr;
    QTableView* resultsView_ = nullptr;
    WaveformWidget* waveform_ = nullptr;
    QLabel* titleLabel_ = nullptr;
    QLabel* loudnessLabel_ = nullptr;
    QLabel* timeLabel_ = nullptr;
    QLabel* statusLabel_ = nullptr;
    QLabel* analysisLabel_ = nullptr;
    QPushButton* playButton_ = nullptr;
    QPushButton* favouriteButton_ = nullptr;
    QPushButton* spectrogramButton_ = nullptr;
    QDoubleSpinBox* pitchBox_ = nullptr;
    QComboBox* channelBox_ = nullptr; // Only for sounds with several.
    QPointer<SelectsDialog> selectsDialog_;

    QList<LibraryEntry> libraries_;
    QHash<int, ScanIssues> skipped_; // By library, from its last scan.
    int selectedFolderId_ = -1;
    bool favouritesFilter_ = false;
    int nextFolderId_ = 1;
    int scansRunning_ = 0;
    quint64 browseToken_ = 0;
    QString notice_; // Shown instead of the next list's count.
    BrowseRequest shown_; // The first page of what the results list holds.
    int64_t total_ = 0;
    int64_t nextOffset_ = 0;
    uint32_t sort_ = WS_SORT_RELEVANCE;
    bool descending_ = false;
    bool browsing_ = false;
    Selects selects_;
    AnalysisStatus analysis_;
    std::optional<SoundFile> selectedFile_;
};

} // namespace ws::ui
