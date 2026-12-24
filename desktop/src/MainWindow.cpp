#include "MainWindow.hpp"

#include "CoreText.hpp"
#include "ExportDialog.hpp"
#include "MetadataDialog.hpp"

#include <QAction>
#include <QActionGroup>
#include <QApplication>
#include <QCloseEvent>
#include <QDesktopServices>
#include <QDialog>
#include <QDialogButtonBox>
#include <QDir>
#include <QFileDialog>
#include <QFileInfo>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QJsonDocument>
#include <QKeyEvent>
#include <QLocale>
#include <QMenu>
#include <QMenuBar>
#include <QMessageBox>
#include <QProcess>
#include <QProgressBar>
#include <QScrollBar>
#include <QShortcut>
#include <QSlider>
#include <QSplitter>
#include <QStatusBar>
#include <QStorageInfo>
#include <QStyle>
#include <QUrl>
#include <QVBoxLayout>
#include <algorithm>

namespace ws::ui {

namespace {
constexpr int kKindRole = Qt::UserRole;
constexpr int kIdRole = Qt::UserRole + 1;
enum SidebarKind { AllLibraries, Favourites, Folder };

QString soundCount(int count) {
    return count == 1 ? MainWindow::tr("1 sound") : MainWindow::tr("%1 sounds").arg(QLocale().toString(count));
}
} // namespace

MainWindow::MainWindow(const QString& dataDir, QWidget* parent)
    : QMainWindow(parent), dataDir_(dataDir), settings_(QDir(dataDir).filePath(QStringLiteral("settings.ini")), QSettings::IniFormat) {
    setWindowTitle(QStringLiteral("WaveSearch"));
    resize(1180, 750);
    setMinimumSize(860, 520);

    qRegisterMetaType<ws::SearchPage>();
    qRegisterMetaType<std::vector<ws::CategoryFacet>>();
    qRegisterMetaType<ws::FileMetadata>();
    qRegisterMetaType<ws::ScanIssues>();
    qRegisterMetaType<ws::ui::Selects>();

    worker_ = new LibraryWorker();
    worker_->moveToThread(&workerThread_);
    connect(&workerThread_, &QThread::finished, worker_, &QObject::deleteLater);
    workerThread_.setStackSize(8 * 1024 * 1024);
    workerThread_.start();

    resultsModel_ = new ResultsModel(this);
    player_ = new PreviewPlayer(this);
    monitor_ = new LibraryMonitor(this);
    refinement_ = new Refinement(ClapPaths::find(dataDir_), this);
    inserter_ = new TimelineInserter(this);
    connect(inserter_, &TimelineInserter::finished, this, [this](const QString& message) { statusLabel_->setText(message); });
    exporter_ = new AudioExporter(this);
    connect(exporter_, &AudioExporter::progressed, this,
            [this](int current, int total) { statusLabel_->setText(tr("Exporting %1 of %2…").arg(current).arg(total)); });
    connect(exporter_, &AudioExporter::finished, this, [this](int exported, int total, const QString& error, quint64 clipped) {
        QString message = tr("Exported %1 of %2 to %3").arg(exported).arg(total).arg(settings_.value(QStringLiteral("exportFolder")).toString());
        if (!error.isEmpty()) message = tr("%1. %2").arg(message, error);
        else if (clipped > 0) message = tr("%1. Some peaks were too loud and clipped; 32-bit float keeps them.").arg(message);
        statusLabel_->setText(message);
        exportAction_->setText(tr("Export…"));
    });
    installer_ = new ModelInstaller(dataDir_, ModelPlan::pinned(), this);
    searches_ = new SearchMemory(settings_, this);

    buildUi();
    connectWorker();
    loadSettings();
    rebuildSidebar();
    qApp->installEventFilter(this);

    onWorker([path = QDir(dataDir_).filePath(QStringLiteral("wavesearch.sqlite"))](LibraryWorker& w) { w.openCatalog(path); });
}

MainWindow::~MainWindow() {
    // Stop admission, cancel, join, then close the catalog.
    qApp->removeEventFilter(this);
    installer_->stop();
    monitor_->stop();
    player_->clear();
    player_->stopAnalysis();
    worker_->cancelActiveQuery();
    ws::Engine::cancelIndexing();
    refinement_->stop();
    QMetaObject::invokeMethod(worker_, &LibraryWorker::closeCatalog, Qt::BlockingQueuedConnection);
    workerThread_.quit();
    workerThread_.wait();
}

void MainWindow::closeEvent(QCloseEvent* event) {
    saveSettings();
    QMainWindow::closeEvent(event);
}

void MainWindow::connectWorker() {
    connect(worker_, &LibraryWorker::catalogOpened, this, [this](bool ok, const QString& error) {
        if (!ok) {
            statusLabel_->setText(tr("Catalog error: %1").arg(error));
            return;
        }
        statusLabel_->setText(libraries_.isEmpty() ? tr("Add a library to start") : tr("Ready"));
        monitor_->setLibraries(libraries_);
        refinement_->start(QThread::LowPriority);
        triggerSearch();
    });
    connect(worker_, &LibraryWorker::folderIndexed, this, [this](int folderId, int count, const QString& error, const ws::ScanIssues& skipped) {
        --scansRunning_;
        monitor_->setScanning(scansRunning_ > 0);
        refinement_->setFlag(WS_REFINEMENT_FLAG_METADATA_SCANNING, scansRunning_ > 0);
        for (auto& library : libraries_)
            if (library.id == folderId && count >= 0) library.fileCount = count;
        if (skipped.total > 0) skipped_.insert(folderId, skipped);
        else skipped_.remove(folderId);
        saveSettings();
        rebuildSidebar();
        if (error.isEmpty() && skipped.total > 0)
            statusLabel_->setText(tr("Indexed %1; %2 could not be read (Library → Skipped Files…)").arg(soundCount(std::max(0, count)), QLocale().toString(skipped.total)));
        else if (error.isEmpty()) statusLabel_->setText(tr("Indexed %1").arg(soundCount(std::max(0, count))));
        else if (error != QStringLiteral("Cancelled")) statusLabel_->setText(tr("Scan failed: %1").arg(error));
        // Refresh in place: a background rescan must not discard tag or similar results.
        if (shown_.kind != BrowseRequest::Kind::Similar) browse(shown_);
        syncSharedTags();
    });
    connect(worker_, &LibraryWorker::folderRemoved, this, [this](int, const QString& error) {
        if (!error.isEmpty()) statusLabel_->setText(error);
        triggerSearch();
    });
    connect(worker_, &LibraryWorker::browseFinished, this,
            [this](quint64 token, ws::SearchPage page) {
                if (token != browseToken_) return;
                browsing_ = false;
                refinement_->setFlag(WS_REFINEMENT_FLAG_SEARCHING, false);
                if (!page.error.empty()) {
                    statusLabel_->setText(QString::fromStdString(page.error));
                    return;
                }
                total_ = page.total;
                if (shown_.token != token) {
                    resultsModel_->appendResults(std::move(page.files));
                } else {
                    QHash<int, QString> names;
                    for (const auto& library : libraries_) names.insert(library.id, library.name);
                    const auto selected = selection();
                    resultsModel_->setResults(std::move(page.files), names);
                    // Keep the selection when a refresh still shows the same sounds.
                    if (const int row = selectedFile_ ? resultsModel_->rowOf(selectedFile_->fileId) : -1; row >= 0) resultsView_->selectRow(row);
                    for (const auto& file : selected) {
                        if (const int row = resultsModel_->rowOf(file.fileId); row >= 0)
                            resultsView_->selectionModel()->select(resultsModel_->index(row, 0), QItemSelectionModel::Select | QItemSelectionModel::Rows);
                    }
                }
                if (libraries_.isEmpty()) statusLabel_->setText(tr("Add a library to start"));
                else if (page.approximate) statusLabel_->setText(tr("%1 that come close; nothing has these words").arg(soundCount(static_cast<int>(total_))));
                else statusLabel_->setText(notice_.isEmpty() ? soundCount(static_cast<int>(total_)) : notice_);
                notice_.clear();
            });
    connect(worker_, &LibraryWorker::categoriesLoaded, this, [this](const std::vector<ws::CategoryFacet>& facets) {
        const QSignalBlocker blocker(categoryBox_);
        categoryBox_->clear();
        categoryBox_->addItem(tr("All UCS Categories"), QString());
        for (const auto& facet : facets) {
            categoryBox_->addItem(QStringLiteral("%1 · %2 (%3)").arg(QString::fromStdString(facet.category), QString::fromStdString(facet.subcategory)).arg(facet.fileCount),
                                  QString::fromStdString(facet.catId));
        }
    });
    connect(worker_, &LibraryWorker::metadataLoaded, resultsModel_, &ResultsModel::setMetadata);
    connect(worker_, &LibraryWorker::selectsEdited, this, &MainWindow::syncSharedTags);
    connect(&sharedTagsTimer_, &QTimer::timeout, this, &MainWindow::syncSharedTags);
    sharedTagsTimer_.start(60'000);
    connect(worker_, &LibraryWorker::sharedTagsSynced, this, [this](int id, bool received, const QString& error) {
        sharedTagsQueued_.remove(id);
        // The results may be what these tags select.
        if (received && (shown_.kind == BrowseRequest::Kind::Tag || shown_.kind == BrowseRequest::Kind::Collection)) browse(shown_);
        const auto library = std::ranges::find(libraries_, id, &LibraryEntry::id);
        if (error == std::exchange(sharedTagsProblem_, error) || error.isEmpty() || library == libraries_.end()) return;
        if (error == QLatin1String("UnsupportedSharedTags"))
            statusLabel_->setText(tr("Someone shares tags in %1 from a newer WaveSearch. Update to keep receiving them.").arg(library->name));
        else if (error == QLatin1String("AccessDenied") || error == QLatin1String("PermissionDenied") || error == QLatin1String("ReadOnlyFileSystem"))
            statusLabel_->setText(tr("WaveSearch cannot write in %1, so its tags are not shared.").arg(library->name));
        else statusLabel_->setText(tr("The tags in %1 are not shared: %2").arg(library->name, error));
    });
    connect(worker_, &LibraryWorker::metadataRead, this, [this](const QByteArray& json, const QString& error) {
        const auto sounds = std::exchange(metadataSounds_, {});
        if (sounds.empty()) return;
        if (error.isEmpty()) showMetadataDialog(sounds, QJsonDocument::fromJson(json).object());
        else statusLabel_->setText(MetadataDialog::explain(error));
    });
    connect(worker_, &LibraryWorker::metadataEdited, this, [this](int changed, int total, const QString& error) {
        // A renamed sound may no longer match the search, but stays in the player.
        if (selectedFile_) {
            const QString path = catalogPath(selectedFile_->fileId);
            if (!path.isEmpty()) {
                selectedFile_->path = path.toStdString();
                selectedFile_->name = QFileInfo(path).fileName().toStdString();
                titleLabel_->setText(QFileInfo(path).fileName());
                player_->load(selectedFile_->fileId, path, false);
            }
        }
        const QString result = tr("Changed %1 of %2 files").arg(changed).arg(total);
        notice_ = result;
        browse(shown_);
        if (!error.isEmpty()) QMessageBox::warning(this, tr("Edit Metadata"), tr("%1. %2").arg(result, MetadataDialog::explain(error)));
    });
    connect(worker_, &LibraryWorker::selectsLoaded, this, [this](const Selects& selects) {
        selects_ = selects;
        updateFavouriteButton();
        if (selectsDialog_) selectsDialog_->setSelects(selects_);
        if (shown_.kind == BrowseRequest::Kind::Favourites && !browsing_ && shown_.folderId == selectedFolderId_) triggerSearch();
    });
    connect(worker_, &LibraryWorker::operationNotice, this, [this](const QString& message, bool isError) {
        statusLabel_->setText(message);
        if (isError) QMessageBox::warning(selectsDialog_ ? static_cast<QWidget*>(selectsDialog_) : this, tr("WaveSearch"), message);
    });
    connect(worker_, &LibraryWorker::backupRestored, this, [this] {
        centralWidget()->setEnabled(true);
        menuBar()->setEnabled(true);
        refinement_->restart();
        for (const auto& library : std::as_const(libraries_)) monitor_->requestFullScan(library.id); // Reconcile with today's files.
        triggerSearch();
    });

    connect(monitor_, &LibraryMonitor::rescanNeeded, this,
            [this](int id, const QStringList& directories) { startScan(id, directories, false); });
    connect(monitor_, &LibraryMonitor::availabilityChanged, this, [this] {
        refinement_->setFolders(monitor_->available());
        rebuildSidebar();
    });
    connect(monitor_, &LibraryMonitor::watchFailed, this,
            [this](const QString& message) { statusLabel_->setText(tr("Changes are not followed automatically: %1").arg(message)); });
    connect(refinement_, &Refinement::statusChanged, this, &MainWindow::showAnalysis);
    connect(installer_, &ModelInstaller::finished, this, [this](bool installed, const QString& error) {
        refinement_->setClap(ClapPaths::find(dataDir_));
        if (centralWidget()->isEnabled()) refinement_->restart(); // Otherwise a restore will.
        if (installed) statusLabel_->setText(tr("Semantic search is installed. Sounds are analyzed in the background."));
        else statusLabel_->setText(error.isEmpty() ? tr("Semantic search installation cancelled") : error);
    });
}

void MainWindow::buildUi() {
    buildMenus();
    auto* splitter = new QSplitter(Qt::Horizontal, this);
    splitter->addWidget(buildSidebar());
    splitter->addWidget(buildWorkspace());
    splitter->setStretchFactor(1, 1);
    splitter->setSizes({230, 950});
    splitter->setChildrenCollapsible(false);
    setCentralWidget(splitter);

    statusLabel_ = new QLabel(tr("Opening catalog…"), this);
    statusBar()->addWidget(statusLabel_, 1);
    analysisLabel_ = new QLabel(this);
    statusBar()->addPermanentWidget(analysisLabel_);

    auto* focusSearch = new QShortcut(QKeySequence(Qt::CTRL | Qt::Key_K), this);
    connect(focusSearch, &QShortcut::activated, this, [this] {
        searchEdit_->setFocus();
        searchEdit_->selectAll();
    });
}

void MainWindow::buildMenus() {
    auto* menu = menuBar()->addMenu(tr("&Library"));
    menu->addAction(tr("Add Library…"), QKeySequence(Qt::CTRL | Qt::SHIFT | Qt::Key_O), this, &MainWindow::addLibraryFolder);
    menu->addAction(tr("Re-index Selected Library"), this, [this] { reindexSelectedLibrary(false); });
    menu->addAction(tr("Deep Re-index Selected Library"), this, [this] { reindexSelectedLibrary(true); });
    menu->addAction(tr("Skipped Files…"), this, [this] { showSkippedFiles(selectedFolderId_); });
    auto* share = menu->addAction(tr("Share Tags with Your Team"));
    share->setCheckable(true);
    connect(share, &QAction::triggered, this, [this](bool checked) { setSharesTags(selectedFolderId_, checked); });
    connect(menu, &QMenu::aboutToShow, this, [this, share] {
        const auto library = std::ranges::find(libraries_, selectedFolderId_, &LibraryEntry::id);
        share->setEnabled(library != libraries_.end());
        share->setChecked(library != libraries_.end() && library->sharesTags);
    });
    menu->addAction(tr("Remove Selected Library"), this, &MainWindow::removeSelectedLibrary);
    menu->addSeparator();
    menu->addAction(tr("Tags, Collections && Selects…"), this, &MainWindow::openSelectsDialog);
    metadataAction_ = menu->addAction(tr("Edit Metadata…"), QKeySequence(Qt::CTRL | Qt::Key_I), this, &MainWindow::editMetadata);
    exportAction_ = menu->addAction(tr("Export…"), QKeySequence(Qt::CTRL | Qt::Key_E), this, &MainWindow::exportSelection);
    for (const auto& editor : TimelineEditor::installed()) {
        auto* action = menu->addAction(tr("Insert at the Playhead of %1").arg(editor.name), this, [this, editor] { insertInTimeline(editor); });
        if (insertActions_.isEmpty()) action->setShortcut(QKeySequence(Qt::CTRL | Qt::SHIFT | Qt::Key_T));
        insertActions_.append(action);
    }

    auto* analysisMenu = menu->addMenu(tr("Background Analysis"));
    auto* modes = new QActionGroup(this);
    const auto addMode = [&](const QString& title, uint32_t mode) {
        auto* action = analysisMenu->addAction(title);
        action->setCheckable(true);
        action->setData(mode);
        modes->addAction(action);
    };
    addMode(tr("When Idle"), WS_REFINEMENT_MODE_BALANCED);
    addMode(tr("Always"), WS_REFINEMENT_MODE_COMPLETE);
    addMode(tr("Off"), WS_REFINEMENT_MODE_FAST_ONLY);
    const uint mode = settings_.value(QStringLiteral("refinementMode"), WS_REFINEMENT_MODE_BALANCED).toUInt();
    for (auto* action : modes->actions()) action->setChecked(action->data().toUInt() == mode);
    refinement_->setMode(mode);
    connect(modes, &QActionGroup::triggered, this, [this](const QAction* action) {
        settings_.setValue(QStringLiteral("refinementMode"), action->data());
        refinement_->setMode(action->data().toUInt());
    });

    menu->addAction(tr("Semantic Search…"), this, &MainWindow::openSemanticDialog);

    menu->addSeparator();
    menu->addAction(tr("Create Catalog Backup…"), this, [this] {
        const QString destination = QFileDialog::getSaveFileName(this, tr("Create Backup"), {}, tr("SQLite (*.sqlite)"));
        if (!destination.isEmpty()) onWorker([destination](LibraryWorker& w) { w.createBackup(destination); });
    });
    menu->addAction(tr("Restore Catalog Backup…"), this, [this] {
        const QString source = QFileDialog::getOpenFileName(this, tr("Restore Backup"), {}, tr("SQLite (*.sqlite)"));
        if (!source.isEmpty()) restoreBackup(source);
    });
    menu->addSeparator();
    menu->addAction(tr("Quit"), QKeySequence::Quit, this, &QWidget::close);
}

QWidget* MainWindow::buildSidebar() {
    auto* container = new QWidget(this);
    auto* layout = new QVBoxLayout(container);
    layout->setContentsMargins(8, 8, 8, 8);
    sidebar_ = new QListWidget(container);
    sidebar_->setAccessibleName(tr("Libraries"));
    connect(sidebar_, &QListWidget::currentItemChanged, this, [this](const QListWidgetItem* current, const QListWidgetItem*) {
        if (!current) return;
        const int kind = current->data(kKindRole).toInt();
        favouritesFilter_ = kind == Favourites;
        selectedFolderId_ = kind == Folder ? current->data(kIdRole).toInt() : -1;
        onWorker([folder = selectedFolderId_](LibraryWorker& w) { w.loadCategories(folder); });
        triggerSearch();
    });
    auto* add = new QPushButton(tr("+ Add Library"), container);
    connect(add, &QPushButton::clicked, this, &MainWindow::addLibraryFolder);
    layout->addWidget(sidebar_);
    layout->addWidget(add);
    return container;
}

QWidget* MainWindow::buildWorkspace() {
    auto* workspace = new QWidget(this);
    auto* layout = new QVBoxLayout(workspace);
    layout->setContentsMargins(10, 10, 10, 10);
    layout->setSpacing(8);

    auto* searchRow = new QHBoxLayout();
    searchEdit_ = new QLineEdit(workspace);
    searchEdit_->setAccessibleName(tr("Search"));
    searchEdit_->setPlaceholderText(tr("Search filenames, metadata, duration (<2s), operators (OR, -term, cat:, tag:, fmt:)…"));
    searchEdit_->setClearButtonEnabled(true);
    connect(searchEdit_, &QLineEdit::textChanged, this, &MainWindow::triggerSearch);
    categoryBox_ = new QComboBox(workspace);
    categoryBox_->setAccessibleName(tr("UCS category"));
    categoryBox_->setMinimumWidth(180);
    categoryBox_->setMaximumWidth(260);
    categoryBox_->addItem(tr("All UCS Categories"), QString());
    connect(categoryBox_, &QComboBox::activated, this, [this](int index) {
        // The filter lives in the query, so replace an earlier one there.
        QStringList words = searchEdit_->text().split(u' ', Qt::SkipEmptyParts);
        words.removeIf([](const QString& word) { return word.startsWith(QStringLiteral("cat:"), Qt::CaseInsensitive); });
        const QString category = categoryBox_->itemData(index).toString();
        if (!category.isEmpty()) words.append(QStringLiteral("cat:%1").arg(category));
        searchEdit_->setText(words.join(u' '));
    });
    auto* similar = new QPushButton(tr("Find Similar"), workspace);
    connect(similar, &QPushButton::clicked, this, &MainWindow::triggerSimilarSearch);
    auto* searches = new QPushButton(tr("Searches"), workspace);
    searches->setToolTip(tr("Saved and recent searches"));
    auto* searchMenu = new QMenu(searches);
    connect(searchMenu, &QMenu::aboutToShow, this, [this, searchMenu] { fillSearchMenu(searchMenu); });
    searches->setMenu(searchMenu);
    searchRow->addWidget(searchEdit_, 1);
    searchRow->addWidget(searches);
    searchRow->addWidget(categoryBox_);
    searchRow->addWidget(similar);
    layout->addLayout(searchRow);

    resultsView_ = new QTableView(workspace);
    resultsView_->setAccessibleName(tr("Results"));
    resultsView_->setModel(resultsModel_);
    resultsView_->setSelectionBehavior(QAbstractItemView::SelectRows);
    resultsView_->setSelectionMode(QAbstractItemView::ExtendedSelection);
    resultsView_->setDragEnabled(true);
    resultsView_->setDragDropMode(QAbstractItemView::DragOnly);
    resultsView_->setAlternatingRowColors(true);
    resultsView_->setContextMenuPolicy(Qt::CustomContextMenu);
    resultsView_->verticalHeader()->setVisible(false);
    resultsView_->horizontalHeader()->setStretchLastSection(false);
    resultsView_->horizontalHeader()->setSectionResizeMode(ResultsModel::NameColumn, QHeaderView::Stretch);
    resultsView_->setColumnWidth(ResultsModel::DurationColumn, 72);
    resultsView_->setColumnWidth(ResultsModel::FormatColumn, 84);
    resultsView_->setColumnWidth(ResultsModel::ChannelsColumn, 44);
    resultsView_->setColumnWidth(ResultsModel::DateColumn, 92);
    resultsView_->setColumnWidth(ResultsModel::LibraryColumn, 150);
    resultsView_->horizontalHeader()->setSectionsClickable(true);
    connect(resultsView_->horizontalHeader(), &QHeaderView::sectionClicked, this, &MainWindow::sortByColumn);
    sort_ = settings_.value(QStringLiteral("sort"), WS_SORT_RELEVANCE).toUInt();
    if (sort_ > WS_SORT_SAMPLE_RATE) sort_ = WS_SORT_RELEVANCE;
    descending_ = settings_.value(QStringLiteral("sortDescending"), false).toBool();
    connect(resultsView_->selectionModel(), &QItemSelectionModel::currentRowChanged, this,
            [this](const QModelIndex& current, const QModelIndex&) { if (current.isValid()) selectRow(current.row()); });
    connect(resultsView_->selectionModel(), &QItemSelectionModel::selectionChanged, this, [this] {
        const auto count = static_cast<int>(resultsView_->selectionModel()->selectedRows().size());
        if (count > 1) statusLabel_->setText(tr("%1 of %2 selected").arg(QLocale().toString(count), soundCount(static_cast<int>(total_))));
        else if (count == 1) statusLabel_->setText(soundCount(static_cast<int>(total_)));
        updateFavouriteButton();
    });
    connect(resultsView_, &QTableView::doubleClicked, this, [this](const QModelIndex& index) { selectRow(index.row(), true); });
    connect(resultsView_->verticalScrollBar(), &QScrollBar::valueChanged, this, [this](int value) {
        const auto* bar = resultsView_->verticalScrollBar();
        if (value >= bar->maximum() - bar->pageStep()) browseMore();
    });
    connect(resultsView_, &QTableView::customContextMenuRequested, this, [this](const QPoint& position) {
        const QModelIndex index = resultsView_->indexAt(position);
        if (!index.isValid()) return;
        if (!resultsView_->selectionModel()->isRowSelected(index.row())) resultsView_->selectRow(index.row());
        QMenu menu(this);
        menu.addAction(tr("Play Preview"), player_, &PreviewPlayer::playFromSelectionStart);
        menu.addAction(tr("Find Similar Sounds"), this, &MainWindow::triggerSimilarSearch);
        menu.addAction(favouriteButton_->isChecked() ? tr("Remove from Favourites") : tr("Add to Favourites"), this, &MainWindow::toggleFavourite);
        menu.addAction(tr("Tags and Collections…"), this, &MainWindow::openSelectsDialog);
        menu.addAction(metadataAction_);
        menu.addAction(exportAction_);
        menu.addActions(insertActions_);
        menu.addAction(tr("Reveal in File Manager"), this, &MainWindow::revealSelectedFile);
        menu.exec(resultsView_->viewport()->mapToGlobal(position));
    });
    layout->addWidget(resultsView_, 1);

    auto* titleRow = new QHBoxLayout();
    titleLabel_ = new QLabel(tr("Pick a sound"), workspace);
    titleLabel_->setMinimumWidth(0);
    titleLabel_->setSizePolicy(QSizePolicy::Ignored, QSizePolicy::Preferred);
    QFont titleFont = titleLabel_->font();
    titleFont.setBold(true);
    titleFont.setPointSize(titleFont.pointSize() + 1);
    titleLabel_->setFont(titleFont);
    loudnessLabel_ = new QLabel(workspace);
    titleRow->addWidget(titleLabel_, 1);
    titleRow->addWidget(loudnessLabel_);
    layout->addLayout(titleRow);

    waveform_ = new WaveformWidget(workspace);
    connect(waveform_, &WaveformWidget::seekRequested, player_, &PreviewPlayer::seek);
    connect(waveform_, &WaveformWidget::selectionChanged, player_, &PreviewPlayer::setSelection);
    layout->addWidget(waveform_);

    auto* transport = new QHBoxLayout();
    playButton_ = new QPushButton(tr("Play"), workspace);
    connect(playButton_, &QPushButton::clicked, player_, &PreviewPlayer::togglePlayPause);
    auto* loop = new QPushButton(tr("Loop"), workspace);
    loop->setCheckable(true);
    connect(loop, &QPushButton::toggled, player_, &PreviewPlayer::setLooping);
    spectrogramButton_ = new QPushButton(tr("Spectrogram"), workspace);
    spectrogramButton_->setCheckable(true);
    connect(spectrogramButton_, &QPushButton::toggled, this, [this](bool shows) {
        waveform_->setShowsSpectrogram(shows);
        player_->setSpectrogramWanted(shows);
    });
    auto* rate = new QComboBox(workspace);
    rate->setAccessibleName(tr("Speed"));
    rate->setToolTip(tr("Speed, without changing the pitch"));
    for (const double value : {0.5, 0.75, 1.0, 1.5, 2.0}) rate->addItem(QStringLiteral("%1×").arg(value), value);
    rate->setCurrentIndex(2);
    connect(rate, &QComboBox::currentIndexChanged, this, [this, rate](int index) { player_->setPlaybackRate(rate->itemData(index).toDouble()); });
    pitchBox_ = new QDoubleSpinBox(workspace);
    pitchBox_->setAccessibleName(tr("Pitch"));
    pitchBox_->setToolTip(tr("Pitch in semitones, without changing the speed"));
    pitchBox_->setRange(-24, 24);
    pitchBox_->setDecimals(1);
    pitchBox_->setSuffix(tr(" st"));
    pitchBox_->setKeyboardTracking(false);
    connect(pitchBox_, &QDoubleSpinBox::valueChanged, player_, &PreviewPlayer::setPitch);
    channelBox_ = new QComboBox(workspace);
    channelBox_->setAccessibleName(tr("Channel"));
    channelBox_->setToolTip(tr("Listen to one channel alone, such as a single microphone"));
    channelBox_->setSizeAdjustPolicy(QComboBox::AdjustToMinimumContentsLengthWithIcon); // Track names can be long.
    channelBox_->setMinimumContentsLength(9);
    channelBox_->hide();
    connect(channelBox_, &QComboBox::activated, player_, [this](int index) { player_->setSoloChannel(index - 1); });
    connect(player_, &PreviewPlayer::soloChannelChanged, this, [this](int channel) { channelBox_->setCurrentIndex(channel + 1); });
    connect(player_, &PreviewPlayer::channelsChanged, this, [this](const QStringList& names) {
        channelBox_->clear();
        channelBox_->addItem(tr("All channels"));
        for (qsizetype i = 0; i < names.size(); ++i)
            channelBox_->addItem(names[i].isEmpty() ? tr("Channel %1").arg(i + 1) : QStringLiteral("%1 · %2").arg(i + 1).arg(names[i]));
        channelBox_->setVisible(!names.isEmpty());
    });
    favouriteButton_ = new QPushButton(tr("Favourite"), workspace);
    favouriteButton_->setCheckable(true);
    favouriteButton_->setEnabled(false);
    connect(favouriteButton_, &QPushButton::clicked, this, &MainWindow::toggleFavourite);
    auto* selects = new QPushButton(tr("Tags…"), workspace);
    connect(selects, &QPushButton::clicked, this, &MainWindow::openSelectsDialog);
    auto* reveal = new QPushButton(tr("Reveal"), workspace);
    connect(reveal, &QPushButton::clicked, this, &MainWindow::revealSelectedFile);
    timeLabel_ = new QLabel(QStringLiteral("0:00 / 0:00"), workspace);
    auto* volume = new QSlider(Qt::Horizontal, workspace);
    volume->setAccessibleName(tr("Volume"));
    volume->setRange(0, 100);
    volume->setMinimumWidth(50);
    volume->setMaximumWidth(120);
    connect(volume, &QSlider::valueChanged, this, [this](int value) {
        player_->setVolume(value / 100.0);
        settings_.setValue(QStringLiteral("volume"), value);
    });
    volume->setValue(settings_.value(QStringLiteral("volume"), 80).toInt());
    for (QWidget* control : std::initializer_list<QWidget*>{playButton_, loop, spectrogramButton_, rate, pitchBox_, channelBox_, favouriteButton_, selects, reveal})
        transport->addWidget(control);
    transport->addStretch(1);
    transport->addWidget(timeLabel_);
    transport->addWidget(volume);
    layout->addLayout(transport);

    connect(player_, &PreviewPlayer::playingChanged, this, [this](bool playing) {
        playButton_->setText(playing ? tr("Pause") : tr("Play"));
        refinement_->setFlag(WS_REFINEMENT_FLAG_PLAYING, playing);
    });
    connect(player_, &PreviewPlayer::analyzingChanged, this,
            [this](bool analyzing) { refinement_->setFlag(WS_REFINEMENT_FLAG_SELECTED_ANALYSIS, analyzing); });
    connect(player_, &PreviewPlayer::waveformChanged, this, [this](const WaveformPtr& waveform) {
        waveform_->setWaveform(waveform);
        QStringList parts;
        if (waveform && waveform->lufs) parts << tr("%1 LUFS").arg(QLocale().toString(*waveform->lufs, 'f', 1));
        if (waveform && waveform->samplePeak) parts << tr("%1 dBFS peak").arg(QLocale().toString(*waveform->samplePeak, 'f', 1));
        loudnessLabel_->setText(parts.join(QStringLiteral(" · ")));
    });
    connect(player_, &PreviewPlayer::spectrogramChanged, waveform_, &WaveformWidget::setSpectrogram);
    connect(player_, &PreviewPlayer::failed, this, [this](const QString& message) { statusLabel_->setText(message); });
    connect(player_, &PreviewPlayer::playheadChanged, this, [this](double fraction, qint64 positionMs, qint64 durationMs) {
        waveform_->setPlayhead(fraction);
        const auto format = [](qint64 ms) {
            const qint64 seconds = std::max<qint64>(0, ms) / 1000;
            return QStringLiteral("%1:%2").arg(seconds / 60).arg(seconds % 60, 2, 10, QLatin1Char('0'));
        };
        timeLabel_->setText(QStringLiteral("%1 / %2").arg(format(positionMs), format(durationMs)));
    });
    return workspace;
}

bool MainWindow::eventFilter(QObject* watched, QEvent* event) {
    switch (event->type()) {
    case QEvent::MouseButtonPress:
    case QEvent::Wheel:
        refinement_->noteActivity();
        return false;
    case QEvent::KeyPress:
        refinement_->noteActivity();
        break;
    default:
        return false;
    }
    const auto* key = static_cast<QKeyEvent*>(event);
    if (watched == searchEdit_ && key->key() == Qt::Key_Escape) {
        resultsView_->setFocus();
        return true;
    }
    if (watched != resultsView_ || (key->modifiers() & ~Qt::KeypadModifier) != Qt::NoModifier) return false;
    const int row = resultsView_->currentIndex().row();
    switch (key->key()) {
    case Qt::Key_Escape:
    case Qt::Key_Slash:
        searchEdit_->setFocus();
        searchEdit_->selectAll();
        return true;
    case Qt::Key_Space:
        player_->togglePlayPause();
        return true;
    case Qt::Key_Return:
    case Qt::Key_Enter:
        player_->playFromSelectionStart();
        return true;
    case Qt::Key_J:
        if (row + 1 < resultsModel_->rowCount()) resultsView_->selectRow(row + 1);
        return true;
    case Qt::Key_K:
        if (row > 0) resultsView_->selectRow(row - 1);
        return true;
    case Qt::Key_I:
        waveform_->markIn();
        return true;
    case Qt::Key_O:
        waveform_->markOut();
        return true;
    case Qt::Key_B:
        revealSelectedFile();
        return true;
    default:
        return false;
    }
}

void MainWindow::loadSettings() {
    const int count = settings_.beginReadArray(QStringLiteral("libraries"));
    for (int i = 0; i < count; ++i) {
        settings_.setArrayIndex(i);
        LibraryEntry entry;
        entry.id = settings_.value(QStringLiteral("id")).toInt();
        entry.name = settings_.value(QStringLiteral("name")).toString();
        entry.path = settings_.value(QStringLiteral("path")).toString();
        entry.volume = settings_.value(QStringLiteral("volume")).toString();
        entry.fileCount = settings_.value(QStringLiteral("fileCount")).toInt();
        entry.sharesTags = settings_.value(QStringLiteral("sharesTags")).toBool();
        if (entry.id <= 0 || entry.path.isEmpty()) continue;
        libraries_.append(entry);
        nextFolderId_ = std::max(nextFolderId_, entry.id + 1);
    }
    settings_.endArray();
    // IDs are never reused, even after a removal.
    nextFolderId_ = std::max(nextFolderId_, settings_.value(QStringLiteral("nextLibraryId"), 1).toInt());
}

void MainWindow::saveSettings() {
    settings_.beginWriteArray(QStringLiteral("libraries"), static_cast<int>(libraries_.size()));
    for (int i = 0; i < libraries_.size(); ++i) {
        settings_.setArrayIndex(i);
        settings_.setValue(QStringLiteral("id"), libraries_[i].id);
        settings_.setValue(QStringLiteral("name"), libraries_[i].name);
        settings_.setValue(QStringLiteral("path"), libraries_[i].path);
        settings_.setValue(QStringLiteral("volume"), libraries_[i].volume);
        settings_.setValue(QStringLiteral("fileCount"), libraries_[i].fileCount);
        settings_.setValue(QStringLiteral("sharesTags"), libraries_[i].sharesTags);
    }
    settings_.endArray();
    settings_.setValue(QStringLiteral("nextLibraryId"), nextFolderId_);
}

void MainWindow::rebuildSidebar() {
    const QSignalBlocker blocker(sidebar_);
    sidebar_->clear();
    auto* all = new QListWidgetItem(tr("All Libraries"), sidebar_);
    all->setData(kKindRole, AllLibraries);
    auto* favourites = new QListWidgetItem(tr("Favourites"), sidebar_);
    favourites->setData(kKindRole, Favourites);
    QListWidgetItem* active = favouritesFilter_ ? favourites : all;
    for (const auto& library : std::as_const(libraries_)) {
        const QString count = monitor_->isAvailable(library.id) ? QLocale().toString(library.fileCount) : tr("offline");
        auto* item = new QListWidgetItem(QStringLiteral("%1 (%2)").arg(library.name, count), sidebar_);
        item->setData(kKindRole, Folder);
        item->setData(kIdRole, library.id);
        item->setToolTip(QDir::toNativeSeparators(library.path));
        if (skipped_.contains(library.id)) {
            item->setIcon(style()->standardIcon(QStyle::SP_MessageBoxWarning));
            item->setToolTip(tr("%1\nCould not be read: %2").arg(QDir::toNativeSeparators(library.path), QLocale().toString(skipped_[library.id].total)));
        }
        if (!favouritesFilter_ && selectedFolderId_ == library.id) active = item;
    }
    sidebar_->setCurrentItem(active);
}

void MainWindow::startScan(int folderId, const QStringList& directories, bool deep) {
    for (const auto& library : std::as_const(libraries_)) {
        if (library.id != folderId) continue;
        ++scansRunning_;
        monitor_->setScanning(true);
        refinement_->setFlag(WS_REFINEMENT_FLAG_METADATA_SCANNING, true);
        statusLabel_->setText(tr("Indexing %1…").arg(library.name));
        onWorker([folderId, path = library.path, directories, deep](LibraryWorker& w) { w.indexFolder(folderId, path, directories, deep); });
        return;
    }
}

void MainWindow::browse(BrowseRequest request) {
    worker_->cancelActiveQuery();
    request.token = ++browseToken_;
    request.sort = sort_;
    request.descending = descending_;
    shown_ = request;
    nextOffset_ = ws::Engine::kPageSize;
    total_ = 0;
    browsing_ = true;
    showSortIndicator();
    refinement_->setFlag(WS_REFINEMENT_FLAG_SEARCHING, true);
    onWorker([request](LibraryWorker& w) { w.browse(request); });
}

void MainWindow::sortByColumn(int column) {
    const uint32_t sort = ResultsModel::sortOf(column);
    if (sort == WS_SORT_RELEVANCE || shown_.kind == BrowseRequest::Kind::Similar) return showSortIndicator();
    // Both directions, then back to the most relevant first. The newest files are the likely first choice.
    const bool first = sort == WS_SORT_DATE;
    if (sort != sort_) {
        sort_ = sort;
        descending_ = first;
    } else if (descending_ == first) {
        descending_ = !first;
    } else {
        sort_ = WS_SORT_RELEVANCE;
        descending_ = false;
    }
    settings_.setValue(QStringLiteral("sort"), sort_);
    settings_.setValue(QStringLiteral("sortDescending"), descending_);
    browse(shown_);
}

void MainWindow::showSortIndicator() {
    auto* header = resultsView_->horizontalHeader();
    int column = -1;
    for (int i = 0; i < ResultsModel::ColumnCount; ++i) {
        if (sort_ != WS_SORT_RELEVANCE && shown_.kind != BrowseRequest::Kind::Similar && ResultsModel::sortOf(i) == sort_) column = i;
    }
    header->setSortIndicatorShown(column >= 0);
    if (column >= 0) header->setSortIndicator(column, descending_ ? Qt::DescendingOrder : Qt::AscendingOrder);
}

void MainWindow::browseMore() {
    if (nextOffset_ >= total_ || browsing_) return;
    BrowseRequest next = shown_;
    next.token = ++browseToken_; // shown_ keeps the first page's token, which marks this one as a continuation.
    next.offset = static_cast<uint32_t>(nextOffset_);
    nextOffset_ += ws::Engine::kPageSize;
    browsing_ = true;
    onWorker([next](LibraryWorker& w) { w.browse(next); });
}

void MainWindow::triggerSearch() {
    BrowseRequest request;
    request.text = searchEdit_->text();
    request.folderId = selectedFolderId_;
    // Typing leaves the favourites list and searches everything.
    if (favouritesFilter_ && request.text.trimmed().isEmpty()) request.kind = BrowseRequest::Kind::Favourites;
    browse(request);
    const QString query = request.text.trimmed();
    searches_->settle(query, [this, query] { return searchEdit_->text().trimmed() == query && !browsing_ && total_ > 0; });
}

void MainWindow::fillSearchMenu(QMenu* menu) {
    menu->clear();
    // Library names and queries are not mnemonics.
    const auto plain = [](QString text) { return text.replace(u'&', QStringLiteral("&&")); };
    const SavedSearch current{searchEdit_->text().trimmed(), selectedFolderId_};
    if (!current.query.isEmpty())
        menu->addAction(searches_->saved().contains(current) ? tr("Remove from Saved Searches") : tr("Save This Search"), this, [this, current] { searches_->toggle(current); });
    if (!searches_->saved().isEmpty()) menu->addSection(tr("Saved Searches"));
    for (const auto& saved : searches_->saved()) {
        QString title = saved.query;
        for (const auto& library : std::as_const(libraries_))
            if (library.id == saved.folderId) title = tr("%1 — %2").arg(saved.query, library.name);
        menu->addAction(plain(title), this, [this, saved] { runSearch(saved); });
    }
    if (!searches_->recent().isEmpty()) {
        menu->addSection(tr("Recent Searches"));
        for (const QString& query : searches_->recent()) menu->addAction(plain(query), this, [this, query] { searchEdit_->setText(query); });
        menu->addSeparator();
        menu->addAction(tr("Clear Recent Searches"), searches_, &SearchMemory::clearRecent);
    }
    if (menu->isEmpty()) menu->addAction(tr("No Searches Yet"))->setEnabled(false);
}

void MainWindow::runSearch(const SavedSearch& search) {
    // A search saved in a removed library covers every library.
    int row = 0;
    for (int i = 0; i < sidebar_->count(); ++i) {
        const auto* item = sidebar_->item(i);
        if (item->data(kKindRole).toInt() == Folder && item->data(kIdRole).toInt() == search.folderId) row = i;
    }
    sidebar_->setCurrentRow(row);
    searchEdit_->setText(search.query);
}

void MainWindow::triggerSimilarSearch() {
    if (!selectedFile_) {
        statusLabel_->setText(tr("Select a sound first to find similar matches"));
        return;
    }
    BrowseRequest request;
    request.kind = BrowseRequest::Kind::Similar;
    request.similarTo = selectedFile_->fileId;
    request.folderId = selectedFolderId_;
    browse(request);
    statusLabel_->setText(tr("Finding sounds similar to %1…").arg(QString::fromStdString(selectedFile_->name)));
}

void MainWindow::openSelectsDialog() {
    std::optional<std::pair<qint64, qint64>> range;
    const auto duration = static_cast<double>(player_->durationMs());
    const auto sounds = selection();
    const auto ids = selectedIds();
    if (const auto marked = waveform_->selection(); marked && duration > 0 && sounds.size() == 1) {
        range = std::pair(static_cast<qint64>(marked->first * duration), static_cast<qint64>(marked->second * duration));
        if (range->second <= range->first) range.reset();
    }
    SelectsDialog dialog(sounds, range, this);
    selectsDialog_ = &dialog;
    dialog.setSelects(selects_);
    connect(&dialog, &SelectsDialog::tagEdited, this, [this, ids](const QString& tag, bool enabled) {
        onWorker([=](LibraryWorker& w) { w.editTag(ids, tag, enabled); });
    });
    connect(&dialog, &SelectsDialog::collectionEdited, this, [this, ids](const SavedCollection& collection, bool enabled) {
        onWorker([=](LibraryWorker& w) { w.editCollection(ids, collection, enabled); });
    });
    connect(&dialog, &SelectsDialog::renameRequested, this, [this](uint32_t kind, const QString& from, const QString& to) {
        onWorker([=](LibraryWorker& w) { w.renameSelects(kind, from, to); });
        const auto browsed = kind == WS_SELECTS_TAG ? BrowseRequest::Kind::Tag : BrowseRequest::Kind::Collection;
        if (shown_.kind == browsed && shown_.text == from) {
            BrowseRequest renamed = shown_;
            renamed.text = to;
            browse(renamed);
        }
    });
    connect(&dialog, &SelectsDialog::browseRequested, this, [this](uint32_t kind, const QString& name) {
        BrowseRequest request;
        request.kind = kind == WS_SELECTS_TAG ? BrowseRequest::Kind::Tag : BrowseRequest::Kind::Collection;
        request.text = name;
        request.folderId = selectedFolderId_;
        browse(request);
    });
    connect(&dialog, &SelectsDialog::rangeRequested, this, [this, duration](qint64 startMs, qint64 endMs) {
        if (duration <= 0 || static_cast<double>(startMs) >= duration) {
            statusLabel_->setText(tr("The saved range is outside this sound"));
            return;
        }
        waveform_->setSelection(std::pair(static_cast<double>(startMs) / duration, static_cast<double>(endMs) / duration));
    });
    connect(&dialog, &SelectsDialog::exportJsonRequested, this,
            [this](const QString& path) { onWorker([path](LibraryWorker& w) { w.exportSelectsJson(path); }); });
    connect(&dialog, &SelectsDialog::importJsonRequested, this,
            [this](const QString& path) { onWorker([path](LibraryWorker& w) { w.importSelectsJson(path); }); });
    dialog.exec();
}

void MainWindow::selectRow(int row, bool autoplay) {
    const auto* file = resultsModel_->fileAt(row);
    if (!file) return;
    selectedFile_ = *file;
    const QString name = QString::fromStdString(file->name);
    titleLabel_->setText(name);
    titleLabel_->setToolTip(name);
    updateFavouriteButton();
    player_->load(file->fileId, QString::fromStdString(file->path), autoplay);
}

std::vector<SoundFile> MainWindow::selection() const {
    QList<int> rows;
    for (const auto& index : resultsView_->selectionModel()->selectedRows()) rows.append(index.row());
    std::sort(rows.begin(), rows.end());
    std::vector<SoundFile> files;
    for (const int row : std::as_const(rows)) files.push_back(*resultsModel_->fileAt(row));
    // The sound in the player may have left the list.
    if (files.empty() && selectedFile_) files.push_back(*selectedFile_);
    return files;
}

std::vector<int> MainWindow::selectedIds() const {
    std::vector<int> ids;
    for (const auto& file : selection()) ids.push_back(file.fileId);
    return ids;
}

void MainWindow::updateFavouriteButton() {
    const auto ids = selectedIds();
    favouriteButton_->setEnabled(!ids.empty());
    favouriteButton_->setChecked(!ids.empty() && std::ranges::all_of(ids, [this](int id) { return selects_.favourites.contains(id); }));
}

void MainWindow::toggleFavourite() {
    const auto ids = selectedIds();
    if (ids.empty()) return;
    // Marks every sound unless all of them already are.
    const bool enabled = !std::ranges::all_of(ids, [this](int id) { return selects_.favourites.contains(id); });
    onWorker([=](LibraryWorker& w) { w.setFavourite(ids, enabled); });
}

void MainWindow::exportSelection() {
    if (exporter_->isRunning()) {
        exporter_->cancel();
        return;
    }
    const auto sounds = selection();
    if (sounds.empty()) {
        statusLabel_->setText(tr("Select a sound first"));
        return;
    }
    std::vector<RenderJob> jobs;
    for (const auto& sound : sounds) {
        const QString path = QString::fromStdString(sound.path);
        jobs.push_back({path, QFileInfo(path).completeBaseName()});
    }
    QString summary = sounds.size() == 1 ? jobs.front().name : soundCount(static_cast<int>(sounds.size()));
    const double duration = static_cast<double>(player_->durationMs()) / 1000.0;
    if (const auto marked = waveform_->selection(); marked && duration > 0 && sounds.size() == 1) {
        jobs.front().startSeconds = marked->first * duration;
        jobs.front().endSeconds = marked->second * duration;
        summary = tr("%1, from %2 to %3 s").arg(summary, QLocale().toString(jobs.front().startSeconds, 'f', 2), QLocale().toString(jobs.front().endSeconds, 'f', 2));
    }
    ExportDialog dialog(summary, player_->playbackRate(), player_->pitch(), sounds.size() == 1 ? player_->soloChannel() : -1, settings_, this);
    if (dialog.exec() != QDialog::Accepted) return;
    exportAction_->setText(tr("Cancel Export"));
    exporter_->start(std::move(jobs), dialog.renderSettings(), dialog.folder());
}

void MainWindow::editMetadata() {
    const auto sounds = selection();
    if (sounds.empty()) {
        statusLabel_->setText(tr("Select a sound first"));
        return;
    }
    if (sounds.size() > 1) return showMetadataDialog(sounds, {});
    metadataSounds_ = sounds;
    onWorker([path = QString::fromStdString(sounds.front().path)](LibraryWorker& w) { w.readMetadata(path); });
}

void MainWindow::showMetadataDialog(const std::vector<SoundFile>& sounds, const QJsonObject& stored) {
    MetadataDialog dialog(sounds, stored, this);
    if (dialog.exec() != QDialog::Accepted) return;
    std::vector<int> ids;
    for (const auto& sound : sounds) ids.push_back(sound.fileId);
    applyMetadata(ids, dialog.changes(), dialog.renames());
}

void MainWindow::applyMetadata(const std::vector<int>& ids, const QJsonObject& changes, bool renameToUcs) {
    if (changes.isEmpty() && !renameToUcs) return;
    // Windows cannot rename a file the player holds open; the refreshed list loads it again.
    if (selectedFile_ && std::ranges::find(ids, selectedFile_->fileId) != ids.end()) player_->clear();
    statusLabel_->setText(tr("Changing files…"));
    onWorker([ids, json = QJsonDocument(changes).toJson(QJsonDocument::Compact), renameToUcs](LibraryWorker& w) { w.editMetadata(ids, json, renameToUcs); });
}

void MainWindow::insertInTimeline(const TimelineEditor& editor) {
    const auto sounds = selection();
    if (sounds.empty() || sounds.size() > 100) {
        statusLabel_->setText(sounds.empty() ? tr("Select a sound first") : tr("Insert up to 100 sounds at a time"));
        return;
    }
    std::vector<TimelineClip> clips;
    for (const auto& sound : sounds) clips.push_back({sound.path});
    const double duration = static_cast<double>(player_->durationMs()) / 1000.0;
    if (const auto marked = waveform_->selection(); marked && duration > 0 && sounds.size() == 1) {
        clips.front().startSeconds = marked->first * duration;
        clips.front().endSeconds = marked->second * duration;
    }
    statusLabel_->setText(tr("Inserting in %1…").arg(editor.name));
    inserter_->insert(editor, clips);
}

bool MainWindow::addLibrary(const QString& path, QString* problem) {
    const QString folder = QFileInfo(path).canonicalFilePath();
    const auto fail = [&](const QString& message) {
        if (problem) *problem = message;
        return false;
    };
    if (folder.isEmpty() || !QFileInfo(folder).isDir()) return fail(tr("This folder is not available"));
    for (const auto& existing : std::as_const(libraries_)) {
        // The catalog stores each file once, so libraries cannot overlap.
        if (foldersOverlap(existing.path, folder)) return fail(tr("This folder overlaps the library “%1”").arg(existing.name));
    }
    LibraryEntry entry;
    entry.id = nextFolderId_++;
    entry.path = folder;
    entry.name = QFileInfo(folder).fileName();
    if (entry.name.isEmpty()) entry.name = QDir::toNativeSeparators(folder);
    entry.volume = QStorageInfo(folder).rootPath();
    libraries_.append(entry);
    selectedFolderId_ = entry.id;
    favouritesFilter_ = false;
    saveSettings();
    monitor_->setLibraries(libraries_); // Scans what became available.
    rebuildSidebar();
    triggerSearch();
    return true;
}

void MainWindow::addLibraryFolder() {
    const QString path = QFileDialog::getExistingDirectory(this, tr("Choose a sound library folder"));
    QString problem;
    if (!path.isEmpty() && !addLibrary(path, &problem)) QMessageBox::warning(this, tr("WaveSearch"), problem);
}

void MainWindow::removeSelectedLibrary() {
    const int id = selectedFolderId_;
    if (id < 0) return;
    const auto library = std::find_if(libraries_.cbegin(), libraries_.cend(), [id](const auto& entry) { return entry.id == id; });
    if (library == libraries_.cend() ||
        QMessageBox::question(this, tr("Remove Library"), tr("Remove “%1” from WaveSearch? Its sound files are not deleted.").arg(library->name)) != QMessageBox::Yes) return;
    libraries_.erase(library);
    skipped_.remove(id);
    selectedFolderId_ = -1;
    saveSettings();
    monitor_->setLibraries(libraries_);
    refinement_->setFolders(monitor_->available());
    if (scansRunning_ > 0) ws::Engine::cancelIndexing();
    rebuildSidebar();
    onWorker([id](LibraryWorker& w) { w.removeFolder(id); });
}

void MainWindow::setSharesTags(int folderId, bool shares) {
    const auto library = std::ranges::find(libraries_, folderId, &LibraryEntry::id);
    if (library == libraries_.end()) return;
    library->sharesTags = shares;
    saveSettings();
    if (shares) syncSharedTags();
}

void MainWindow::syncSharedTags() {
    if (scansRunning_ > 0) return; // Finishing one comes back here.
    for (const auto& library : std::as_const(libraries_)) {
        if (!library.sharesTags || !monitor_->isAvailable(library.id) || sharedTagsQueued_.contains(library.id)) continue;
        sharedTagsQueued_.insert(library.id);
        onWorker([id = library.id, path = library.path](LibraryWorker& w) { w.syncSharedTags(id, path); });
    }
}

void MainWindow::installSemanticModel() {
    // A loaded model keeps its files open, and restarting picks up the new one.
    refinement_->stop();
    installer_->install();
}

void MainWindow::openSemanticDialog() {
    QDialog dialog(this);
    dialog.setWindowTitle(tr("Semantic Search"));
    auto* layout = new QVBoxLayout(&dialog);
    auto* text = new QLabel(tr("Find sounds by describing them, even when their names say something else. "
        "This downloads the CLAP model (about 800 MB) from Hugging Face and ONNX Runtime %1 from Microsoft. "
        "Every file is verified, and your audio never leaves this computer."
        "<p><a href=\"https://huggingface.co/muzaiten/clap-htsat-base-onnx/tree/d4d4372c9894b975ec118589b4f4328103796e15\">Model card and terms</a> · "
        "<a href=\"https://github.com/LAION-AI/CLAP\">LAION CLAP (Apache 2.0)</a> · "
        "<a href=\"https://github.com/microsoft/onnxruntime/releases/tag/v%1\">ONNX Runtime (MIT)</a></p>").arg(ModelPlan::pinned().runtimeVersion), &dialog);
    text->setWordWrap(true);
    text->setOpenExternalLinks(true);
    text->setMinimumWidth(460);
    auto* state = new QLabel(&dialog);
    state->setWordWrap(true);
    auto* bar = new QProgressBar(&dialog);
    auto* buttons = new QDialogButtonBox(QDialogButtonBox::Close, &dialog);
    auto* action = buttons->addButton(QString(), QDialogButtonBox::ActionRole);
    for (QWidget* widget : std::initializer_list<QWidget*>{text, state, bar, buttons}) layout->addWidget(widget);
    connect(buttons, &QDialogButtonBox::rejected, &dialog, &QDialog::reject);

    const bool customPaths = qEnvironmentVariableIsSet("WS_ORT_LIBRARY") || qEnvironmentVariableIsSet("WS_CLAP_MODEL_DIR");
    const auto refresh = [=, this](const QString& message) {
        const bool busy = installer_->isBusy();
        bar->setVisible(busy);
        action->setEnabled(installer_->isSupported() && !customPaths);
        action->setText(busy ? tr("Cancel Download") : installer_->isInstalled() ? tr("Verify or Repair") : tr("Agree and Download"));
        if (!message.isEmpty()) state->setText(message);
        else if (!installer_->isSupported()) state->setText(tr("ONNX Runtime is not available for this computer."));
        else if (customPaths) state->setText(tr("The model location is set by environment variables."));
        else if (!analysis_.semanticError.isEmpty()) state->setText(tr("Semantic search could not load: %1").arg(analysis_.semanticError));
        else state->setText(installer_->isInstalled() ? tr("Installed.") : tr("Not installed. 1.5 GB of free disk space is needed."));
    };
    connect(action, &QPushButton::clicked, &dialog, [=, this] {
        if (installer_->isBusy()) installer_->cancel();
        else installSemanticModel();
        refresh(installer_->isBusy() ? tr("Starting…") : QString());
    });
    connect(installer_, &ModelInstaller::progressed, &dialog, [=](const QString& step, qint64 bytes, qint64 total) {
        state->setText(step);
        bar->setVisible(true);
        bar->setRange(0, total > 0 ? 1000 : 0);
        if (total > 0) bar->setValue(static_cast<int>(bytes * 1000 / total));
    });
    connect(installer_, &ModelInstaller::finished, &dialog, [=](bool, const QString& error) { refresh(error); });
    refresh({});
    dialog.exec(); // Closing it leaves a running download going.
}

void MainWindow::showSkippedFiles(int folderId) {
    QStringList lines;
    quint64 total = 0;
    for (const auto& library : std::as_const(libraries_)) {
        if (folderId >= 0 && library.id != folderId) continue;
        const ScanIssues skipped = skipped_.value(library.id);
        total += skipped.total;
        for (const auto& issue : skipped.listed) {
            const QString reason = issue.reason == WS_SCAN_ISSUE_PERMISSION ? tr("no permission")
                : issue.reason == WS_SCAN_ISSUE_BUSY ? tr("in use by another program") : tr("disk or name error");
            const QString path = QDir::toNativeSeparators(library.path + u'/' + QString::fromStdString(issue.path));
            lines << (issue.isDirectory ? tr("Folder %1 — %2") : tr("%1 — %2")).arg(path, reason);
        }
    }
    QMessageBox box(this);
    box.setWindowTitle(tr("Skipped Files"));
    if (total == 0) {
        box.setText(tr("The last scan could read every file."));
    } else {
        box.setIcon(QMessageBox::Warning);
        box.setText(tr("The last scan could not read %1 files or folders. Sounds already in the library stay searchable.").arg(QLocale().toString(total)));
        box.setInformativeText(tr("Fix their permissions or close the program using them, then re-index the library."));
        box.setDetailedText(lines.join(u'\n'));
    }
    box.exec();
}

void MainWindow::reindexSelectedLibrary(bool deep) {
    if (selectedFolderId_ < 0) {
        statusLabel_->setText(tr("Choose a library in the sidebar first"));
        return;
    }
    if (!monitor_->isAvailable(selectedFolderId_)) {
        statusLabel_->setText(tr("This library is offline"));
        return;
    }
    startScan(selectedFolderId_, {}, deep);
}

void MainWindow::revealSelectedFile() const {
    if (!selectedFile_) return;
    const QString path = QString::fromStdString(selectedFile_->path);
#ifdef Q_OS_WIN
    QProcess explorer;
    explorer.setProgram(QStringLiteral("explorer.exe"));
    // Explorer parses its own command line; a quoted path keeps commas and spaces.
    explorer.setNativeArguments(QStringLiteral("/select,\"%1\"").arg(QDir::toNativeSeparators(path)));
    explorer.startDetached();
#else
    QDesktopServices::openUrl(QUrl::fromLocalFile(QFileInfo(path).absolutePath()));
#endif
}

void MainWindow::restoreBackup(const QString& source) {
    // Restoring replaces the catalog, so nothing else may use it until backupRestored.
    centralWidget()->setEnabled(false);
    menuBar()->setEnabled(false);
    player_->clear();
    player_->stopAnalysis();
    selectedFile_.reset();
    titleLabel_->setText(tr("Pick a sound"));
    updateFavouriteButton();
    refinement_->stop();
    onWorker([source](LibraryWorker& w) { w.restoreBackup(source); });
}

void MainWindow::showAnalysis(const AnalysisStatus& status) {
    analysis_ = status;
    const auto& counts = status.counts;
    const QString title = [&] {
        switch (status.blocker) {
        case WS_REFINEMENT_BLOCKER_FAST_ONLY: return tr("Analysis off");
        case WS_REFINEMENT_BLOCKER_USER_PAUSED: return tr("Analysis paused");
        case WS_REFINEMENT_BLOCKER_METADATA_SCAN: return tr("Scanning libraries");
        case WS_REFINEMENT_BLOCKER_SEARCH:
        case WS_REFINEMENT_BLOCKER_PLAYBACK:
        case WS_REFINEMENT_BLOCKER_SELECTED_ANALYSIS:
        case WS_REFINEMENT_BLOCKER_WAITING_FOR_IDLE: return tr("Analysis waits until idle");
        case WS_REFINEMENT_BLOCKER_LOW_POWER_MODE:
        case WS_REFINEMENT_BLOCKER_BATTERY_POWER: return tr("Analysis waits for mains power");
        case WS_REFINEMENT_BLOCKER_NO_LIBRARIES: return tr("No library available");
        default: return status.activeQueue ? tr("Analyzing sounds") : tr("Analysis up to date");
        }
    }();
    analysisLabel_->setText(title);
    const auto line = [](const QString& name, qint64 ready, qint64 pending) {
        return tr("%1: %2 of %3").arg(name, QLocale().toString(ready), QLocale().toString(ready + pending));
    };
    QStringList lines{line(tr("Waveforms"), counts.waveform_ready, counts.waveform_pending),
                      line(tr("Similar sounds"), counts.acoustic_ready, counts.acoustic_pending)};
    if (counts.semantic_available) lines << line(tr("Semantic search"), counts.semantic_ready, counts.semantic_pending);
    else if (!refinement_->hasClap()) lines << tr("Semantic search: not installed (Library → Semantic Search…)");
    if (!status.semanticError.isEmpty()) lines << tr("Semantic search could not load: %1").arg(status.semanticError);
    analysisLabel_->setToolTip(lines.join(u'\n'));
}

} // namespace ws::ui
