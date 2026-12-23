#include "MainWindow.hpp"
#include "SelectsDialog.hpp"

#include <QAction>
#include <QApplication>
#include <QCloseEvent>
#include <QComboBox>
#include <QDesktopServices>
#include <QDir>
#include <QFileDialog>
#include <QFileInfo>
#include <QHBoxLayout>
#include <QHeaderView>
#include <QKeyEvent>
#include <QMenu>
#include <QMenuBar>
#include <QMessageBox>
#include <QSettings>
#include <QShortcut>
#include <QSlider>
#include <QSplitter>
#include <QStandardPaths>
#include <QStatusBar>
#include <QUrl>
#include <QVBoxLayout>
#include <algorithm>

namespace ws::ui {

namespace {
constexpr int kSidebarRoleKind = Qt::UserRole;
constexpr int kSidebarRoleId = Qt::UserRole + 1;
constexpr int kSidebarAll = 0;
constexpr int kSidebarFavourites = 1;
constexpr int kSidebarFolder = 2;
} // namespace

MainWindow::MainWindow(QWidget* parent) : QMainWindow(parent) {
    setWindowTitle(QStringLiteral("WaveSearch"));
    resize(1180, 750);

    qRegisterMetaType<std::vector<ws::SoundFile>>("std::vector<ws::SoundFile>");
    qRegisterMetaType<std::vector<ws::CategoryFacet>>("std::vector<ws::CategoryFacet>");
    qRegisterMetaType<std::vector<float>>("std::vector<float>");
    qRegisterMetaType<ws::FileMetadata>("ws::FileMetadata");
    qRegisterMetaType<ws::RefinementStatus>("ws::RefinementStatus");

    worker_ = new LibraryWorker();
    worker_->moveToThread(&workerThread_);
    connect(&workerThread_, &QThread::finished, worker_, &QObject::deleteLater);
    workerThread_.start();

    resultsModel_ = new ResultsModel(this);
    player_ = new PreviewPlayer(this);

    buildUi();
    loadSettings();
    rebuildSidebar();

    connect(worker_, &LibraryWorker::catalogOpened, this, [this](bool ok, const QString& err) {
        if (!ok) {
            statusLabel_->setText(tr("Catalog error: %1").arg(err));
            return;
        }
        statusLabel_->setText(tr("Ready"));
        watchLibraries();
        triggerSearch();
    });

    connect(worker_, &LibraryWorker::folderIndexed, this, [this](int folderId, int count, const QString& err) {
        if (!err.isEmpty()) {
            statusLabel_->setText(tr("Index error: %1").arg(err));
            return;
        }
        for (auto& lib : libraries_) {
            if (lib.id == folderId) lib.fileCount = std::max(0, count);
        }
        saveSettings();
        rebuildSidebar();
        statusLabel_->setText(tr("Indexed %1 sounds").arg(std::max(0, count)));
        triggerSearch();
    });

    connect(worker_, &LibraryWorker::folderRemoved, this, [this](int folderId, const QString& err) {
        if (!err.isEmpty()) {
            statusLabel_->setText(err);
            return;
        }
        libraries_.erase(std::remove_if(libraries_.begin(), libraries_.end(),
                                        [folderId](const LibraryEntry& e) { return e.id == folderId; }),
                         libraries_.end());
        if (selectedFolderId_ == folderId) selectedFolderId_ = -1;
        saveSettings();
        rebuildSidebar();
        watchLibraries();
        triggerSearch();
    });

    connect(worker_, &LibraryWorker::searchFinished, this,
            [this](quint64 token, std::vector<ws::SoundFile> files, bool, const QString& err) {
                if (token != searchToken_) return;
                if (!err.isEmpty()) {
                    statusLabel_->setText(err);
                    return;
                }
                QHash<int, QString> names;
                for (const auto& lib : libraries_) names.insert(lib.id, lib.name);
                resultsModel_->setResults(std::move(files), names);
                statusLabel_->setText(tr("%1 sounds").arg(resultsModel_->rowCount()));
            });

    connect(worker_, &LibraryWorker::categoriesLoaded, this, [this](std::vector<ws::CategoryFacet> facets) {
        categoryBox_->blockSignals(true);
        categoryBox_->clear();
        categoryBox_->addItem(tr("All UCS Categories"), QString());
        for (const auto& f : facets) {
            const QString label = QStringLiteral("%1 · %2 (%3)")
                                      .arg(QString::fromStdString(f.category))
                                      .arg(QString::fromStdString(f.subcategory))
                                      .arg(f.fileCount);
            categoryBox_->addItem(label, QString::fromStdString(f.catId));
        }
        categoryBox_->blockSignals(false);
    });

    connect(worker_, &LibraryWorker::metadataLoaded, this, [this](int fileId, ws::FileMetadata meta) {
        resultsModel_->setMetadata(fileId, meta);
    });

    connect(worker_, &LibraryWorker::waveformLoaded, this,
            [this](quint64 token, int fileId, std::vector<float> peaks) {
                if (token != waveformToken_ || !selectedFile_ || selectedFile_->fileId != fileId) return;
                waveform_->setPeaks(std::move(peaks));
            });

    connect(worker_, &LibraryWorker::operationNotice, this, [this](const QString& msg, bool isError) {
        statusLabel_->setText(msg);
        if (isError) QMessageBox::warning(this, tr("WaveSearch"), msg);
    });

    connect(worker_, &LibraryWorker::statusUpdated, this, [this](ws::RefinementStatus s) {
        statusLabel_->setText(tr("Waveforms %1 · Acoustic %2 · Semantic %3")
                                  .arg(s.waveformReady)
                                  .arg(s.acousticReady)
                                  .arg(s.semanticReady));
    });

    connect(&watcher_, &QFileSystemWatcher::directoryChanged, this, [this](const QString& changedPath) {
        for (const auto& lib : libraries_) {
            const QString prefix = lib.path.endsWith('/') ? lib.path : lib.path + '/';
            if (changedPath == lib.path || changedPath.startsWith(prefix)) {
                const QString rel = QDir(lib.path).relativeFilePath(changedPath);
                const QString arg = (rel == QStringLiteral(".") || rel.startsWith(QStringLiteral(".."))) ? QString() : rel;
                QMetaObject::invokeMethod(worker_, "indexSubtree", Qt::QueuedConnection,
                                          Q_ARG(int, lib.id), Q_ARG(QString, lib.path), Q_ARG(QString, arg));
                break;
            }
        }
    });

    const QString dataDir = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);
    QDir().mkpath(dataDir);
    const QString dbPath = QDir(dataDir).filePath(QStringLiteral("wavesearch.sqlite"));
    QMetaObject::invokeMethod(worker_, "openCatalog", Qt::QueuedConnection, Q_ARG(QString, dbPath));
}

MainWindow::~MainWindow() {
    if (workerThread_.isRunning()) {
        worker_->cancelActiveQuery();
        QMetaObject::invokeMethod(worker_, "closeCatalog", Qt::BlockingQueuedConnection);
        workerThread_.quit();
        workerThread_.wait();
    }
}

void MainWindow::closeEvent(QCloseEvent* event) {
    player_->stop();
    saveSettings();
    QMainWindow::closeEvent(event);
}

void MainWindow::buildUi() {
    // Menus
    auto* libraryMenu = menuBar()->addMenu(tr("&Library"));
    auto* addAct = libraryMenu->addAction(tr("Add Library…"), QKeySequence(Qt::CTRL | Qt::SHIFT | Qt::Key_O));
    connect(addAct, &QAction::triggered, this, &MainWindow::addLibraryFolder);

    auto* reindexAct = libraryMenu->addAction(tr("Re-index Selected Library"));
    connect(reindexAct, &QAction::triggered, this, [this] { reindexSelectedLibrary(false); });

    auto* deepAct = libraryMenu->addAction(tr("Deep Re-index Selected Library"));
    connect(deepAct, &QAction::triggered, this, [this] { reindexSelectedLibrary(true); });

    auto* removeAct = libraryMenu->addAction(tr("Remove Selected Library"));
    connect(removeAct, &QAction::triggered, this, &MainWindow::removeSelectedLibrary);

    libraryMenu->addSeparator();
    auto* selectsAct = libraryMenu->addAction(tr("Tags, Collections & Selects…"));
    connect(selectsAct, &QAction::triggered, this, &MainWindow::openSelectsDialog);

    auto* refineHostAct = libraryMenu->addAction(tr("Decode Next Compressed File for Refinement"));
    connect(refineHostAct, &QAction::triggered, this, [this] {
        QMetaObject::invokeMethod(worker_, "refineNextHostAudio", Qt::QueuedConnection,
                                  Q_ARG(int, selectedFolderId_));
    });

    libraryMenu->addSeparator();
    auto* backupAct = libraryMenu->addAction(tr("Create Catalog Backup…"));
    connect(backupAct, &QAction::triggered, this, [this] {
        const QString dest = QFileDialog::getSaveFileName(this, tr("Create Backup"), {}, tr("SQLite (*.sqlite)"));
        if (!dest.isEmpty()) {
            QMetaObject::invokeMethod(worker_, "createBackup", Qt::QueuedConnection, Q_ARG(QString, dest));
        }
    });

    auto* restoreAct = libraryMenu->addAction(tr("Restore Catalog Backup…"));
    connect(restoreAct, &QAction::triggered, this, [this] {
        const QString src = QFileDialog::getOpenFileName(this, tr("Restore Backup"), {}, tr("SQLite (*.sqlite)"));
        if (!src.isEmpty()) {
            QMetaObject::invokeMethod(worker_, "restoreBackup", Qt::QueuedConnection, Q_ARG(QString, src));
        }
    });

    // Main layout
    auto* splitter = new QSplitter(Qt::Horizontal, this);

    // Sidebar
    auto* sidebarContainer = new QWidget(splitter);
    auto* sideLayout = new QVBoxLayout(sidebarContainer);
    sideLayout->setContentsMargins(8, 8, 8, 8);
    auto* addBtn = new QPushButton(tr("+ Add Library"), sidebarContainer);
    connect(addBtn, &QPushButton::clicked, this, &MainWindow::addLibraryFolder);
    sidebar_ = new QListWidget(sidebarContainer);
    connect(sidebar_, &QListWidget::currentItemChanged, this, [this](QListWidgetItem* current, QListWidgetItem*) {
        if (!current) return;
        const int kind = current->data(kSidebarRoleKind).toInt();
        favouritesFilter_ = (kind == kSidebarFavourites);
        selectedFolderId_ = (kind == kSidebarFolder) ? current->data(kSidebarRoleId).toInt() : -1;
        QMetaObject::invokeMethod(worker_, "loadCategories", Qt::QueuedConnection, Q_ARG(int, selectedFolderId_));
        triggerSearch();
    });
    sideLayout->addWidget(sidebar_);
    sideLayout->addWidget(addBtn);

    // Workspace (search + UCS category + results + waveform/transport)
    auto* workspace = new QWidget(splitter);
    auto* workLayout = new QVBoxLayout(workspace);
    workLayout->setContentsMargins(10, 10, 10, 10);
    workLayout->setSpacing(8);

    auto* searchRow = new QHBoxLayout();
    searchEdit_ = new QLineEdit(workspace);
    searchEdit_->setPlaceholderText(tr("Search filenames, metadata, duration (<2s), operators (OR, -term, cat:, tag:, fmt:)…"));
    searchEdit_->setClearButtonEnabled(true);
    searchEdit_->installEventFilter(this);
    connect(searchEdit_, &QLineEdit::textChanged, this, [this] { triggerSearch(); });

    categoryBox_ = new QComboBox(workspace);
    categoryBox_->setMinimumWidth(180);
    categoryBox_->addItem(tr("All UCS Categories"), QString());
    connect(categoryBox_, &QComboBox::currentIndexChanged, this, [this](int index) {
        const QString catId = categoryBox_->itemData(index).toString();
        if (catId.isEmpty()) return;
        const QString token = QStringLiteral("cat:%1").arg(catId);
        const QString current = searchEdit_->text().trimmed();
        if (!current.contains(token, Qt::CaseInsensitive)) {
            searchEdit_->setText(current.isEmpty() ? token : current + QLatin1Char(' ') + token);
        }
    });

    auto* similarBtn = new QPushButton(tr("Find Similar"), workspace);
    connect(similarBtn, &QPushButton::clicked, this, &MainWindow::triggerSimilarSearch);

    searchRow->addWidget(searchEdit_, 1);
    searchRow->addWidget(categoryBox_);
    searchRow->addWidget(similarBtn);
    workLayout->addLayout(searchRow);

    resultsView_ = new QTableView(workspace);
    resultsView_->setModel(resultsModel_);
    resultsView_->setSelectionBehavior(QAbstractItemView::SelectRows);
    resultsView_->setSelectionMode(QAbstractItemView::SingleSelection);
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
    resultsView_->setColumnWidth(ResultsModel::LibraryColumn, 150);
    resultsView_->installEventFilter(this);

    connect(resultsView_->selectionModel(), &QItemSelectionModel::currentRowChanged,
            this, [this](const QModelIndex& current, const QModelIndex&) {
                if (current.isValid()) selectRow(current.row(), false);
            });
    connect(resultsView_, &QTableView::doubleClicked, this, [this](const QModelIndex& idx) {
        if (idx.isValid()) selectRow(idx.row(), true);
    });
    connect(resultsView_, &QTableView::customContextMenuRequested, this, [this](const QPoint& pos) {
        const QModelIndex idx = resultsView_->indexAt(pos);
        if (!idx.isValid()) return;
        selectRow(idx.row(), false);
        QMenu menu(this);
        menu.addAction(tr("Play Preview"), this, [this] { player_->playFromSelectionStart(); });
        menu.addAction(tr("Find Similar Sounds"), this, &MainWindow::triggerSimilarSearch);
        menu.addAction(tr("Add to Favourites"), this, [this] {
            if (!selectedFile_) return;
            QMetaObject::invokeMethod(worker_, "toggleFavourite", Qt::QueuedConnection,
                                      Q_ARG(int, selectedFile_->fileId), Q_ARG(bool, true));
        });
        menu.addAction(tr("Tags and Collections…"), this, &MainWindow::openSelectsDialog);
        menu.addAction(tr("Reveal in File Manager"), this, &MainWindow::revealSelectedFile);
        menu.exec(resultsView_->viewport()->mapToGlobal(pos));
    });
    workLayout->addWidget(resultsView_, 1);

    titleLabel_ = new QLabel(tr("Pick a sound"), workspace);
    QFont titleFont = titleLabel_->font();
    titleFont.setBold(true);
    titleFont.setPointSize(titleFont.pointSize() + 1);
    titleLabel_->setFont(titleFont);
    workLayout->addWidget(titleLabel_);

    waveform_ = new WaveformWidget(workspace);
    connect(waveform_, &WaveformWidget::seekRequested, player_, &PreviewPlayer::seek);
    connect(waveform_, &WaveformWidget::selectionChanged, player_, &PreviewPlayer::setSelection);
    workLayout->addWidget(waveform_);

    // Transport controls
    auto* transportRow = new QHBoxLayout();
    playButton_ = new QPushButton(tr("Play"), workspace);
    connect(playButton_, &QPushButton::clicked, player_, &PreviewPlayer::togglePlayPause);

    loopButton_ = new QPushButton(tr("Loop"), workspace);
    loopButton_->setCheckable(true);
    connect(loopButton_, &QPushButton::toggled, player_, &PreviewPlayer::setLooping);

    auto* rateBox = new QComboBox(workspace);
    rateBox->addItem(QStringLiteral("0.5×"), 0.5);
    rateBox->addItem(QStringLiteral("0.75×"), 0.75);
    rateBox->addItem(QStringLiteral("1×"), 1.0);
    rateBox->addItem(QStringLiteral("1.5×"), 1.5);
    rateBox->addItem(QStringLiteral("2×"), 2.0);
    rateBox->setCurrentIndex(2);
    connect(rateBox, &QComboBox::currentIndexChanged, this, [this, rateBox](int i) {
        player_->setPlaybackRate(rateBox->itemData(i).toDouble());
    });

    auto* favBtn = new QPushButton(tr("Favourite"), workspace);
    connect(favBtn, &QPushButton::clicked, this, [this] {
        if (!selectedFile_) return;
        QMetaObject::invokeMethod(worker_, "toggleFavourite", Qt::QueuedConnection,
                                  Q_ARG(int, selectedFile_->fileId), Q_ARG(bool, true));
        statusLabel_->setText(tr("Added to Favourites"));
    });

    auto* selectsBtn = new QPushButton(tr("Tags…"), workspace);
    connect(selectsBtn, &QPushButton::clicked, this, &MainWindow::openSelectsDialog);

    auto* revealBtn = new QPushButton(tr("Reveal"), workspace);
    connect(revealBtn, &QPushButton::clicked, this, &MainWindow::revealSelectedFile);

    timeLabel_ = new QLabel(QStringLiteral("0:00 / 0:00"), workspace);

    auto* volumeSlider = new QSlider(Qt::Horizontal, workspace);
    volumeSlider->setRange(0, 100);
    volumeSlider->setValue(80);
    volumeSlider->setMaximumWidth(120);
    connect(volumeSlider, &QSlider::valueChanged, this, [this](int v) {
        player_->setVolume(static_cast<double>(v) / 100.0);
    });

    transportRow->addWidget(playButton_);
    transportRow->addWidget(loopButton_);
    transportRow->addWidget(rateBox);
    transportRow->addWidget(favBtn);
    transportRow->addWidget(selectsBtn);
    transportRow->addWidget(revealBtn);
    transportRow->addStretch(1);
    transportRow->addWidget(timeLabel_);
    transportRow->addWidget(volumeSlider);
    workLayout->addLayout(transportRow);

    connect(player_, &PreviewPlayer::playingChanged, this, [this](bool playing) {
        playButton_->setText(playing ? tr("Pause") : tr("Play"));
    });
    connect(player_, &PreviewPlayer::playheadChanged, this, [this](double frac, qint64 posMs, qint64 durMs) {
        waveform_->setPlayhead(frac);
        auto fmt = [](qint64 ms) {
            const qint64 sec = std::max<qint64>(0, ms) / 1000;
            return QStringLiteral("%1:%2").arg(sec / 60).arg(sec % 60, 2, 10, QLatin1Char('0'));
        };
        timeLabel_->setText(QStringLiteral("%1 / %2").arg(fmt(posMs), fmt(durMs)));
    });

    splitter->addWidget(sidebarContainer);
    splitter->addWidget(workspace);
    splitter->setStretchFactor(0, 0);
    splitter->setStretchFactor(1, 1);
    splitter->setSizes({230, 950});
    setCentralWidget(splitter);

    statusLabel_ = new QLabel(tr("Opening catalog…"), this);
    statusBar()->addWidget(statusLabel_, 1);

    auto* focusSearchShortcut = new QShortcut(QKeySequence(Qt::CTRL | Qt::Key_K), this);
    connect(focusSearchShortcut, &QShortcut::activated, this, [this] {
        searchEdit_->setFocus();
        searchEdit_->selectAll();
    });
}

bool MainWindow::eventFilter(QObject* watched, QEvent* event) {
    if (event->type() != QEvent::KeyPress) return QMainWindow::eventFilter(watched, event);
    auto* key = static_cast<QKeyEvent*>(event);

    if (watched == searchEdit_ && key->key() == Qt::Key_Escape) {
        resultsView_->setFocus();
        return true;
    }

    if (watched == resultsView_ && key->modifiers() == Qt::NoModifier) {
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
            break;
        }
    }
    return QMainWindow::eventFilter(watched, event);
}

void MainWindow::loadSettings() {
    QSettings settings(QStringLiteral("WaveSearch"), QStringLiteral("WaveSearch"));
    const int count = settings.beginReadArray(QStringLiteral("libraries"));
    for (int i = 0; i < count; ++i) {
        settings.setArrayIndex(i);
        LibraryEntry entry;
        entry.id = settings.value(QStringLiteral("id")).toInt();
        entry.name = settings.value(QStringLiteral("name")).toString();
        entry.path = settings.value(QStringLiteral("path")).toString();
        entry.fileCount = settings.value(QStringLiteral("fileCount")).toInt();
        if (entry.id > 0 && !entry.path.isEmpty()) {
            libraries_.append(entry);
            nextFolderId_ = std::max(nextFolderId_, entry.id + 1);
        }
    }
    settings.endArray();
}

void MainWindow::saveSettings() const {
    QSettings settings(QStringLiteral("WaveSearch"), QStringLiteral("WaveSearch"));
    settings.beginWriteArray(QStringLiteral("libraries"), libraries_.size());
    for (int i = 0; i < libraries_.size(); ++i) {
        settings.setArrayIndex(i);
        settings.setValue(QStringLiteral("id"), libraries_[i].id);
        settings.setValue(QStringLiteral("name"), libraries_[i].name);
        settings.setValue(QStringLiteral("path"), libraries_[i].path);
        settings.setValue(QStringLiteral("fileCount"), libraries_[i].fileCount);
    }
    settings.endArray();
}

void MainWindow::rebuildSidebar() {
    sidebar_->blockSignals(true);
    sidebar_->clear();

    auto* allItem = new QListWidgetItem(tr("All Libraries"), sidebar_);
    allItem->setData(kSidebarRoleKind, kSidebarAll);

    auto* favItem = new QListWidgetItem(tr("Favourites"), sidebar_);
    favItem->setData(kSidebarRoleKind, kSidebarFavourites);

    QListWidgetItem* activeItem = favouritesFilter_ ? favItem : allItem;
    for (const auto& lib : libraries_) {
        auto* item = new QListWidgetItem(QStringLiteral("%1 (%2)").arg(lib.name).arg(lib.fileCount), sidebar_);
        item->setData(kSidebarRoleKind, kSidebarFolder);
        item->setData(kSidebarRoleId, lib.id);
        item->setToolTip(lib.path);
        if (!favouritesFilter_ && selectedFolderId_ == lib.id) activeItem = item;
    }
    sidebar_->setCurrentItem(activeItem);
    sidebar_->blockSignals(false);
}

void MainWindow::triggerSearch() {
    worker_->cancelActiveQuery();
    const quint64 token = ++searchToken_;
    QMetaObject::invokeMethod(worker_, "runSearch", Qt::QueuedConnection,
                              Q_ARG(quint64, token),
                              Q_ARG(QString, searchEdit_->text()),
                              Q_ARG(int, selectedFolderId_),
                              Q_ARG(bool, favouritesFilter_));
}

void MainWindow::triggerSimilarSearch() {
    if (!selectedFile_) {
        statusLabel_->setText(tr("Select a sound first to find similar matches"));
        return;
    }
    worker_->cancelActiveQuery();
    const quint64 token = ++searchToken_;
    statusLabel_->setText(tr("Finding sounds similar to %1…").arg(QString::fromStdString(selectedFile_->name)));
    QMetaObject::invokeMethod(worker_, "runExampleSearch", Qt::QueuedConnection,
                              Q_ARG(quint64, token),
                              Q_ARG(int, selectedFile_->fileId),
                              Q_ARG(QString, QString::fromStdString(selectedFile_->path)),
                              Q_ARG(int, selectedFolderId_));
}

void MainWindow::openSelectsDialog() {
    SelectsDialog dialog(selectedFile_, this);
    connect(&dialog, &SelectsDialog::addTagRequested, this, [this](int fileId, const QString& tag) {
        QMetaObject::invokeMethod(worker_, "addTag", Qt::QueuedConnection,
                                  Q_ARG(int, fileId), Q_ARG(QString, tag));
    });
    connect(&dialog, &SelectsDialog::addCollectionRequested, this, [this](int fileId, const QString& name) {
        qint64 startMs = -1;
        qint64 endMs = -1;
        if (auto range = waveform_->selection(); range && player_->durationMs() > 0) {
            startMs = static_cast<qint64>(range->first * static_cast<double>(player_->durationMs()));
            endMs = static_cast<qint64>(range->second * static_cast<double>(player_->durationMs()));
            if (endMs <= startMs) { startMs = -1; endMs = -1; }
        }
        QMetaObject::invokeMethod(worker_, "addCollection", Qt::QueuedConnection,
                                  Q_ARG(int, fileId), Q_ARG(QString, name),
                                  Q_ARG(qint64, startMs), Q_ARG(qint64, endMs));
    });
    connect(&dialog, &SelectsDialog::browseTagRequested, this, [this](const QString& tag) {
        worker_->cancelActiveQuery();
        const quint64 token = ++searchToken_;
        QMetaObject::invokeMethod(worker_, "runSelectsBrowse", Qt::QueuedConnection,
                                  Q_ARG(quint64, token), Q_ARG(uint32_t, WS_SELECTS_TAG),
                                  Q_ARG(QString, tag), Q_ARG(int, selectedFolderId_));
    });
    connect(&dialog, &SelectsDialog::browseCollectionRequested, this, [this](const QString& name) {
        worker_->cancelActiveQuery();
        const quint64 token = ++searchToken_;
        QMetaObject::invokeMethod(worker_, "runSelectsBrowse", Qt::QueuedConnection,
                                  Q_ARG(quint64, token), Q_ARG(uint32_t, WS_SELECTS_COLLECTION),
                                  Q_ARG(QString, name), Q_ARG(int, selectedFolderId_));
    });
    connect(&dialog, &SelectsDialog::exportJsonRequested, this, [this](const QString& dest) {
        QMetaObject::invokeMethod(worker_, "exportSelectsJson", Qt::QueuedConnection, Q_ARG(QString, dest));
    });
    connect(&dialog, &SelectsDialog::importJsonRequested, this, [this](const QString& src) {
        QMetaObject::invokeMethod(worker_, "importSelectsJson", Qt::QueuedConnection, Q_ARG(QString, src));
    });
    dialog.exec();
}

void MainWindow::selectRow(int row, bool autoplay) {
    const auto* file = resultsModel_->fileAt(row);
    if (!file) return;
    selectedFile_ = *file;
    const QString qpath = QString::fromStdString(file->path);
    titleLabel_->setText(QString::fromStdString(file->name));
    player_->load(qpath, autoplay);

    const quint64 token = ++waveformToken_;
    QMetaObject::invokeMethod(worker_, "loadWaveform", Qt::QueuedConnection,
                              Q_ARG(quint64, token), Q_ARG(int, file->fileId), Q_ARG(QString, qpath));
}

void MainWindow::addLibraryFolder() {
    const QString path = QFileDialog::getExistingDirectory(this, tr("Choose a sound library folder"));
    if (path.isEmpty()) return;
    const QString normalized = QDir(path).absolutePath();
    for (const auto& existing : libraries_) {
        if (existing.path == normalized) return;
    }
    LibraryEntry entry;
    entry.id = nextFolderId_++;
    entry.path = normalized;
    entry.name = QFileInfo(normalized).fileName();
    if (entry.name.isEmpty()) entry.name = normalized;
    libraries_.append(entry);
    selectedFolderId_ = entry.id;
    favouritesFilter_ = false;
    saveSettings();
    rebuildSidebar();
    watchLibraries();
    statusLabel_->setText(tr("Indexing %1…").arg(entry.name));
    QMetaObject::invokeMethod(worker_, "indexFolder", Qt::QueuedConnection,
                              Q_ARG(int, entry.id), Q_ARG(QString, entry.path), Q_ARG(bool, false));
}

void MainWindow::removeSelectedLibrary() {
    if (selectedFolderId_ < 0) return;
    QMetaObject::invokeMethod(worker_, "removeFolder", Qt::QueuedConnection, Q_ARG(int, selectedFolderId_));
}

void MainWindow::reindexSelectedLibrary(bool deep) {
    for (const auto& lib : libraries_) {
        if (lib.id == selectedFolderId_) {
            statusLabel_->setText(tr("Indexing %1…").arg(lib.name));
            QMetaObject::invokeMethod(worker_, "indexFolder", Qt::QueuedConnection,
                                      Q_ARG(int, lib.id), Q_ARG(QString, lib.path), Q_ARG(bool, deep));
            return;
        }
    }
}

void MainWindow::revealSelectedFile() const {
    if (!selectedFile_) return;
    const QFileInfo info(QString::fromStdString(selectedFile_->path));
    QDesktopServices::openUrl(QUrl::fromLocalFile(info.absolutePath()));
}

void MainWindow::watchLibraries() {
    if (!watcher_.directories().isEmpty()) {
        watcher_.removePaths(watcher_.directories());
    }
    QStringList dirs;
    for (const auto& lib : libraries_) {
        if (QDir(lib.path).exists()) dirs.append(lib.path);
    }
    if (!dirs.isEmpty()) watcher_.addPaths(dirs);
}

} // namespace ws::ui
