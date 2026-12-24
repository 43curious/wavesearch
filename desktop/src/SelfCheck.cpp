#include "MetadataDialog.hpp"
#include "SelfCheck.hpp"

#include "AudioExporter.hpp"
#include "Pcm.hpp"

#include "MainWindow.hpp"

#include <QApplication>
#include <QCryptographicHash>
#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QHeaderView>
#include <QJsonDocument>
#include <QMenu>
#include <QMimeData>
#include <QProcess>
#include <QSslSocket>
#include <QTemporaryDir>
#include <QtMath>
#include <algorithm>
#include <cstdio>
#include <functional>
#include <memory>

namespace ws::ui {

namespace {

int failures = 0;

void check(bool passed, const char* what, const QString& detail = {}) {
    if (!passed) ++failures;
    std::fprintf(stderr, "%s: %s%s%s\n", passed ? "PASS" : "FAIL", what, detail.isEmpty() || passed ? "" : " — ", passed ? "" : qPrintable(detail));
}

bool waitFor(const std::function<bool()>& condition, int milliseconds = 20'000) {
    QElapsedTimer timer;
    timer.start();
    while (!condition()) {
        if (timer.elapsed() > milliseconds) return false;
        QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
        QThread::msleep(2);
    }
    return true;
}

bool writeTone(const QString& path, double seconds, double frequency) {
    constexpr int rate = 48'000;
    const auto frames = static_cast<quint32>(seconds * rate);
    QByteArray bytes("RIFF");
    const auto put = [&](quint32 value, int size) { for (int i = 0; i < size; ++i) bytes.append(static_cast<char>(value >> (8 * i))); };
    put(36 + frames * 4, 4);
    bytes.append("WAVEfmt ");
    put(16, 4); put(1, 2); put(2, 2); put(rate, 4); put(rate * 4, 4); put(4, 2); put(16, 2);
    bytes.append("data");
    put(frames * 4, 4);
    for (quint32 i = 0; i < frames; ++i) {
        // A sweep, because fingerprints need changing content.
        const double t = static_cast<double>(i) / rate;
        const auto sample = static_cast<quint32>(static_cast<qint16>(12'000 * qSin(2 * M_PI * (frequency + 900 * t) * t)));
        put(sample & 0xFFFF, 2);
        put(sample & 0xFFFF, 2);
    }
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size();
}

QByteArray contents(const QString& path) {
    QFile file(path);
    return file.open(QIODevice::ReadOnly) ? file.readAll() : QByteArray();
}

/// Installs a tiny stand-in for the model from local files.
void checkInstaller(const QString& scratch) {
    check(QSslSocket::supportsSsl(), "secure downloads are available", QSslSocket::sslLibraryBuildVersionString());
    const QString source = scratch + QStringLiteral("/Modelo ñ");
    const QString data = scratch + QStringLiteral("/Datos ñ");
    QDir().mkpath(source + QStringLiteral("/runtime/lib"));
    QDir().mkpath(data);
    const auto write = [](const QString& path, const QByteArray& bytes) {
        QFile file(path);
        return file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size();
    };
    write(source + QStringLiteral("/manifest.json"), "manifest");
    write(source + QStringLiteral("/runtime/lib/library"), "runtime");
#ifdef Q_OS_WIN
    const QString tar = qEnvironmentVariable("SystemRoot") + QStringLiteral("\\System32\\tar.exe"), archive = QStringLiteral("runtime.zip");
    const QStringList arguments{QStringLiteral("-a"), QStringLiteral("-cf"), archive, QStringLiteral("runtime")};
#else
    const QString tar = QStringLiteral("tar"), archive = QStringLiteral("runtime.tgz");
    const QStringList arguments{QStringLiteral("-czf"), archive, QStringLiteral("runtime")};
#endif
    QProcess pack;
    pack.setWorkingDirectory(source);
    pack.start(tar, arguments);
    pack.waitForFinished();
    const auto artifact = [&](const QString& name, const QString& path) {
        const QString file = source + u'/' + name;
        return ModelArtifact{path, QUrl::fromLocalFile(file), QCryptographicHash::hash(contents(file), QCryptographicHash::Sha256).toHex(), 1024 * 1024};
    };
    ModelPlan plan{{artifact(QStringLiteral("manifest.json"), QStringLiteral("model/manifest.json")), artifact(archive, archive)},
                   QStringLiteral("runtime/lib/library"), QStringLiteral("test")};
    const auto install = [&](const ModelPlan& wanted) {
        ModelInstaller installer(data, wanted);
        std::optional<bool> result;
        QString problem;
        QObject::connect(&installer, &ModelInstaller::finished, &installer, [&](bool ok, const QString& error) { result = ok; problem = error; });
        installer.install();
        waitFor([&] { return result.has_value(); });
        return std::pair(result.value_or(false), problem);
    };
    const QString bundle = data + QStringLiteral("/wavesearch-clap/");
    ModelPlan damaged = plan;
    damaged.files.front().sha256 = QByteArray(64, '0');
    const auto rejected = install(damaged);
    check(!rejected.first && !rejected.second.isEmpty() && QDir(data).isEmpty(QDir::AllEntries | QDir::Hidden | QDir::NoDotAndDotDot),
          "a damaged download leaves nothing behind", rejected.second);
    const auto installed = install(plan);
    check(installed.first && contents(bundle + plan.runtimeLibrary) == "runtime" && !QFile::exists(bundle + archive), "model installs", installed.second);
    write(bundle + QStringLiteral("model/manifest.json"), "broken");
    const auto repaired = install(plan);
    check(repaired.first && contents(bundle + QStringLiteral("model/manifest.json")) == "manifest", "damaged model is repaired", repaired.second);
}

} // namespace

int SelfCheck::run(const QString& fixtures, const QString& screenshot) {
    QTemporaryDir scratch;
    const QString data = scratch.filePath(QStringLiteral("data"));
    // Accents and spaces exercise UTF-8 paths through every layer.
    const QString root = QFileInfo(scratch.path()).canonicalFilePath() + QStringLiteral("/Biblioteca de sonidos ñ");
    const QString weather = root + QStringLiteral("/Weather");
    QDir().mkpath(data);
    QDir().mkpath(weather);
    writeTone(root + QStringLiteral("/Metal Door Slam.wav"), 1.0, 300);
    writeTone(weather + QStringLiteral("/Heavy Rain.wav"), 3.0, 500);
    int expected = 2;
    for (const QFileInfo& source : QDir(fixtures).entryInfoList({QStringLiteral("codec-*")}, QDir::Files))
        expected += QFile::copy(source.filePath(), root + u'/' + source.fileName()) ? 1 : 0;
    check(expected > 2, "fixtures found", fixtures);
    checkInstaller(scratch.path());

    {
        MainWindow window(data);
        window.show();
        auto& model = *window.resultsModel_;
        auto& player = *window.player_;
        const auto status = [&] { return window.statusLabel_->text(); };
        const auto settled = [&] { return !window.browsing_; };
        const auto indexed = [&] { return window.libraries_.size() == 1 && window.scansRunning_ == 0 ? window.libraries_.first().fileCount : -1; };
        const auto finds = [&](const QString& query, const QString& name) {
            window.searchEdit_->setText(query);
            return waitFor([&] { return settled() && model.rowCount() > 0 && QString::fromStdString(model.fileAt(0)->name) == name; }, 5'000);
        };

        check(waitFor([&] { return status() == MainWindow::tr("Add a library to start"); }), "catalog opens", status());
        QString problem;
        check(window.addLibrary(root, &problem), "library added", problem);
        check(!window.addLibrary(weather), "overlapping library rejected");
        check(waitFor([&] { return indexed() == expected; }), "library scanned", QString::number(indexed()));
        check(waitFor([&] { return settled() && model.rowCount() == expected; }), "library browses without a query", QString::number(model.rowCount()));
        window.sidebar_->setCurrentRow(0);
        check(waitFor([&] { return settled() && model.rowCount() == expected; }), "all libraries browse without a query", QString::number(model.rowCount()));

        const auto durations = [&](auto inOrder) {
            return waitFor([&] {
                bool sorted = settled() && model.rowCount() == expected;
                for (int row = 1; sorted && row < expected; ++row) sorted = inOrder(model.fileAt(row - 1)->durationMs, model.fileAt(row)->durationMs);
                return sorted && window.resultsView_->horizontalHeader()->isSortIndicatorShown();
            }, 5'000);
        };
        window.sortByColumn(ResultsModel::DurationColumn);
        check(durations(std::less_equal<>()), "shortest first", status());
        window.sortByColumn(ResultsModel::DurationColumn);
        check(durations(std::greater_equal<>()), "longest first", status());
        window.sortByColumn(ResultsModel::DurationColumn);
        check(waitFor(settled) && !window.resultsView_->horizontalHeader()->isSortIndicatorShown(), "sorting returns to relevance", status());

        check(finds(QStringLiteral("door"), QStringLiteral("Metal Door Slam.wav")), "text search");
        check(finds(QStringLiteral("path:weather >2s"), QStringLiteral("Heavy Rain.wav")), "path and duration operators");
        if (model.rowCount() == 0) return 1;
        {   // Pausing leaves one entry for a query, not one for each letter.
            window.searches_->settle(QStringLiteral("rai"), [] { return true; }, 0);
            waitFor([&] { return !window.searches_->recent().isEmpty(); }, 2'000);
            window.searches_->settle(QStringLiteral("rain"), [] { return true; }, 0);
            check(waitFor([&] { return window.searches_->recent() == QStringList{QStringLiteral("rain")}; }, 2'000), "recent searches",
                  window.searches_->recent().join(u'|'));
            const SavedSearch saved{QStringLiteral("rain & >2s"), window.libraries_.first().id};
            window.searches_->toggle(saved);
            QMenu menu;
            window.fillSearchMenu(&menu);
            check(SearchMemory(window.settings_).saved() == QList{saved} && menu.actions().size() == 7, "saved searches persist", QString::number(menu.actions().size()));
            window.runSearch({QStringLiteral("rain >2s"), saved.folderId});
            check(waitFor([&] { return settled() && model.rowCount() == 1 && window.selectedFolderId_ == saved.folderId; }, 5'000), "a saved search returns to its library", status());
            window.runSearch({QStringLiteral("path:weather >2s"), -1});
            check(waitFor([&] { return settled() && model.rowCount() == 1 && window.selectedFolderId_ == -1; }, 5'000), "a search across libraries", status());
        }
        const SoundFile rain = *model.fileAt(0);
        const QString rainPath = QString::fromStdString(rain.path);
        check(QFile::exists(rainPath), "result path opens", rainPath);

        WaveformPtr waveform;
        QImage spectrogram;
        QString playerError;
        QObject::connect(&player, &PreviewPlayer::waveformChanged, &window, [&](const WaveformPtr& value) { waveform = value; });
        QObject::connect(&player, &PreviewPlayer::spectrogramChanged, &window, [&](const QImage& value) { spectrogram = value; });
        QObject::connect(&player, &PreviewPlayer::failed, &window, [&](const QString& message) { playerError = message; });
        window.resultsView_->selectRow(0);
        check(waitFor([&] { return waveform && !player.isAnalyzing(); }), "waveform analyzed", playerError);
        check(waveform && waveform->channels == 2 && waveform->lufs && waveform->samplePeak, "stereo waveform with loudness");
        check(waitFor([&] { return player.durationMs() > 2'900 && player.durationMs() < 3'100; }), "preview loads", playerError);
        window.spectrogramButton_->setChecked(true);
        check(waitFor([&] { return !spectrogram.isNull(); }), "spectrogram analyzed", playerError);

        // The rendered copy replaces the source and keeps the timeline.
        window.pitchBox_->setValue(-5);
        check(waitFor([&] { return player.rendered_ && player.durationMs() > 2'900 && player.durationMs() < 3'100; }), "pitch shift keeps the duration", playerError);
        window.pitchBox_->setValue(0);
        check(waitFor([&] { return !player.rendered_ && player.durationMs() > 2'900; }), "original pitch returns", playerError);

        check(waitFor([&] { return window.channelBox_->count() == 3; }) && window.channelBox_->itemText(2) == QStringLiteral("2 · R"), "channels are named", window.channelBox_->itemText(2));
        window.channelBox_->setCurrentIndex(2);
        emit window.channelBox_->activated(2);
        check(waitFor([&] { return player.rendered_ && player.durationMs() > 2'900 && player.durationMs() < 3'100; }) && player.soloChannel() == 1, "one channel plays alone", playerError);
        {
            const auto right = [&](const QString& path, int channel) {
                std::vector<float> samples;
                const auto result = decodePcm(path, [&](const float* input, qint64 frames, const PcmInfo& info) {
                    for (qint64 frame = 0; frame < frames; ++frame) samples.push_back(input[frame * info.channels + channel]);
                    return true;
                }, [] { return false; });
                return std::pair(result.info.channels, samples);
            };
            const QString copy = scratch.path() + QStringLiteral("/copy.wav");
            QFile file(copy);
            check(file.open(QIODevice::WriteOnly) && file.write(player.rendered_->data()) > 0, "solo copy kept");
            file.close();
            const auto source = right(rainPath, 1), heard = right(copy, 0);
            check(heard.first == 1 && heard.second == source.second, "the solo copy is the second channel");
            RenderSettings settings;
            settings.bits = 32;
            settings.channel = 1;
            const auto exported = renderAudio({rainPath, QStringLiteral("solo")}, settings, scratch.path(), [] { return false; });
            check(right(exported.path, 0) == heard, "one channel exports as mono", exported.error);
            settings.channel = 2;
            check(renderAudio({rainPath, QStringLiteral("none")}, settings, scratch.path(), [] { return false; }).path.isEmpty(), "a missing channel is an error");
        }
        player.setSoloChannel(-1);
        check(waitFor([&] { return !player.rendered_ && player.durationMs() > 2'900; }) && window.channelBox_->currentIndex() == 0, "all channels return", playerError);

        window.toggleFavourite();
        check(waitFor([&] { return window.selects_.favourites.contains(rain.fileId) && window.favouriteButton_->isChecked(); }, 5'000), "favourite saved", status());
        window.onWorker([id = rain.fileId](LibraryWorker& w) {
            w.editTag({id}, QStringLiteral("keeper"), true);
            w.editCollection({id}, {QStringLiteral("Trailer"), 500, 1500}, true);
        });
        check(finds(QStringLiteral("tag:keeper"), QStringLiteral("Heavy Rain.wav")), "tags are searchable");
        check(waitFor([&] { return window.selects_.files.value(rain.fileId).collections.size() == 1; }, 5'000), "collections keep their range");
        window.onWorker([](LibraryWorker& w) { w.renameSelects(WS_SELECTS_COLLECTION, QStringLiteral("Trailer"), QStringLiteral("Teaser")); });
        check(waitFor([&] { return window.selects_.collections.contains(QStringLiteral("Teaser")); }, 5'000), "collections rename", status());

        // Several sounds drag and change together, and survive a refresh.
        window.searchEdit_->clear();
        waitFor([&] { return settled() && model.rowCount() == expected; }, 5'000);
        window.resultsView_->selectAll();
        const std::unique_ptr<QMimeData> dragged(model.mimeData(window.resultsView_->selectionModel()->selectedIndexes()));
        check(dragged->urls().size() == expected, "several sounds drag together", QString::number(dragged->urls().size()));
        window.toggleFavourite(); // One of them already is.
        check(waitFor([&] { return window.selects_.favourites.size() == expected && window.favouriteButton_->isChecked(); }, 5'000), "several favourites saved", status());
        window.browse(window.shown_);
        check(waitFor(settled) && static_cast<int>(window.selection().size()) == expected, "a refresh keeps the selection", status());
        window.toggleFavourite();
        check(waitFor([&] { return window.selects_.favourites.isEmpty(); }, 5'000), "several favourites removed", status());
        window.resultsView_->selectRow(model.rowOf(rain.fileId));
        window.toggleFavourite();

        {   // Exports render the speed, range and format, and never replace a file.
            RenderSettings settings;
            settings.speed = 2.0;
            settings.semitones = 5.0;
            settings.fadeOutSeconds = 0.1;
            settings.sampleRate = 44'100;
            settings.bits = 16;
            const RenderJob job{QString::fromStdString(model.fileAt(0)->path), QStringLiteral("Exportación"), 0.5, 1.5};
            const QString first = scratch.path() + QStringLiteral("/Exportación.wav");
            for (const QString& path : {first, scratch.path() + QStringLiteral("/Exportación 2.wav")}) {
                const auto result = renderAudio(job, settings, scratch.path(), [] { return false; });
                check(result.path == path, "export written", result.path + result.error);
            }
            const auto written = decodePcm(first, [](const float*, qint64, const PcmInfo&) { return true; }, [] { return false; });
            check(written.info.sampleRate == 44'100 && std::abs(written.info.frames - 22'050) <= 1, "export has the chosen format and length",
                  QString::number(written.info.frames));
            bool finished = false;
            AudioExporter exporter;
            QObject::connect(&exporter, &AudioExporter::finished, &window, [&](int exported, int total) { finished = exported == 2 && total == 3; });
            exporter.start({{job.source, QStringLiteral("a")}, {QStringLiteral("/missing"), QStringLiteral("b")}, {job.source, QStringLiteral("c")}}, {}, scratch.path());
            check(waitFor([&] { return finished; }, 10'000), "one failure does not stop a batch export");
        }
#ifndef Q_OS_WIN
        {   // A stand-in for Resolve's interpreter keeps the script it was given.
            const QString interpreter = scratch.path() + QStringLiteral("/fake editor.sh");
            const QString received = scratch.path() + QStringLiteral("/received.lua");
            QFile program(interpreter);
            check(program.open(QIODevice::WriteOnly) && program.write("#!/bin/sh\ncp \"$2\" \"$(dirname \"$0\")/received.lua\"\necho 'WAVESEARCH ok'\n") > 0, "stand-in editor written");
            program.close();
            program.setPermissions(QFile::ReadOwner | QFile::WriteOwner | QFile::ExeOwner);
            window.insertInTimeline({WS_EDITOR_RESOLVE, QStringLiteral("Editor"), interpreter});
            check(waitFor([&] { return status().contains(QStringLiteral("Inserted at the playhead")); }, 5'000), "sound inserted in an editor", status());
            QFile script(received);
            check(script.open(QIODevice::ReadOnly) && script.readAll().startsWith("local clips = {"), "editor received the script");
        }
#endif

        window.refinement_->setMode(WS_REFINEMENT_MODE_COMPLETE);
        const auto refined = [&] {
            const auto& counts = window.analysis_.counts;
            return counts.acoustic_ready == expected && counts.waveform_ready >= expected && counts.acoustic_pending == 0;
        };
        check(waitFor(refined, 60'000), "background analysis covers every format",
              QStringLiteral("%1\n%2\nfailed: %3").arg(window.analysisLabel_->text(), window.analysisLabel_->toolTip()).arg(window.analysis_.counts.acoustic_failed));
        if (ClapPaths::find(data).available()) // Optional, so only checked where it is installed.
            check(waitFor([&] { return window.analysis_.counts.semantic_ready == expected; }, 60'000), "semantic analysis covers every format",
                  window.analysisLabel_->toolTip());
        window.triggerSimilarSearch();
        check(waitFor([&] { return settled() && model.rowCount() > 0; }, 5'000), "similar sounds", status());

        const QSize size = window.size();
        window.resize(window.minimumSize());
        QCoreApplication::processEvents();
        check(window.size() == QSize(860, 520), "controls fit the smallest window", QStringLiteral("needs %1×%2").arg(window.width()).arg(window.height()));
        window.resize(size);
        window.searchEdit_->clear();
        waitFor([&] { return settled() && model.rowCount() == expected; }, 5'000);
        if (!screenshot.isEmpty()) {
            for (int row = 0; row < model.rowCount(); ++row)
                if (model.fileAt(row)->fileId == rain.fileId) window.resultsView_->selectRow(row);
            waitFor([] { return false; }, 300);
            check(window.grab().save(screenshot), "screenshot saved", screenshot);
            window.spectrogramButton_->setChecked(false);
            const QFileInfo info(screenshot);
            check(window.grab().save(info.dir().filePath(info.completeBaseName() + QStringLiteral("-waveform.") + info.suffix())), "waveform screenshot saved");
        }

#ifndef Q_OS_WIN
        // One unreadable file must not hold back the rest of its library.
        const QString locked = root + QStringLiteral("/Locked.wav");
        writeTone(locked, 1.0, 600);
        if (QFile::setPermissions(locked, {}) && !QFile(locked).open(QIODevice::ReadOnly)) {
            window.startScan(window.libraries_.first().id, {}, false);
            check(waitFor([&] { return window.scansRunning_ == 0 && window.skipped_.value(window.libraries_.first().id).total == 1; }), "unreadable file is listed", status());
            check(indexed() == expected, "library stays complete beside an unreadable file", QString::number(indexed()));
        }
        QFile::setPermissions(locked, QFile::ReadOwner | QFile::WriteOwner);
        QFile::remove(locked);
        window.startScan(window.libraries_.first().id, {}, false);
        check(waitFor([&] { return window.scansRunning_ == 0 && window.skipped_.isEmpty(); }), "a clean scan clears the list", status());
#endif

#if defined(Q_OS_LINUX) || defined(Q_OS_WIN)
        QDir(root).mkpath(QStringLiteral("New/Deep"));
        writeTone(root + QStringLiteral("/New/Deep/Glass Break.wav"), 1.0, 700);
        check(waitFor([&] { return indexed() == expected + 1; }), "new file in a new folder appears", QString::number(indexed()));
        writeTone(root + QStringLiteral("/New/Deep/Glass Shatter.wav"), 1.0, 800);
        check(waitFor([&] { return indexed() == expected + 2; }), "later file in that folder appears", QString::number(indexed()));
        QFile::remove(root + QStringLiteral("/New/Deep/Glass Break.wav"));
        check(waitFor([&] { return indexed() == expected + 1; }), "deleted file disappears", QString::number(indexed()));
#endif

        {   // A teammate's file in the library adds a tag; ours carries the local ones.
            const QDir shared(root + QStringLiteral("/.wavesearch/tags"));
            shared.mkpath(QStringLiteral("."));
            QFile teammate(shared.filePath(QStringLiteral("teammate.json")));
            const QByteArray lines = R"({"version":1,"entries":[{"path":"Weather/Heavy Rain.wav","kind":1,"name":"equipo","changed_ms":5,"present":true}]})";
            check(teammate.open(QIODevice::WriteOnly) && teammate.write(lines) == lines.size(), "teammate's tags written");
            teammate.close();
            window.setSharesTags(window.libraries_.first().id, true);
            check(finds(QStringLiteral("tag:equipo"), QStringLiteral("Heavy Rain.wav")), "a teammate's tag arrives", status());
            const auto offered = [&](const QByteArray& name) {
                for (const QFileInfo& file : shared.entryInfoList({QStringLiteral("*.json")}, QDir::Files))
                    if (file.fileName() != QStringLiteral("teammate.json") && contents(file.filePath()).contains(name)) return true;
                return false;
            };
            check(waitFor([&] { return offered("keeper") && offered("Teaser"); }, 5'000), "local tags and collections are offered");
            window.onWorker([id = rain.fileId](LibraryWorker& w) { w.editTag({id}, QStringLiteral("nuevo"), true); });
            check(waitFor([&] { return offered("nuevo"); }, 5'000), "a new tag is offered at once", status());
        }

        {   // Metadata goes into the file, which keeps its audio, tags and analysis.
            const QByteArray original = contents(rainPath);
            const auto stored = [](const QString& path) {
                return QJsonDocument::fromJson(QByteArray::fromStdString(ws::Engine::readMetadata(path.toStdString()).value_or(""))).object();
            };
            MetadataDialog dialog({rain}, stored(rainPath));
            check(dialog.changes().isEmpty(), "an untouched form changes nothing");
            dialog.description_->setPlainText(QStringLiteral("Lluvia sobre uralita"));
            dialog.category_->setCurrentText(QStringLiteral("RAIN"));
            dialog.subcategory_->setCurrentIndex(dialog.subcategory_->findData(QStringLiteral("RAINConc")));
            check(dialog.changes().size() == 2 && dialog.rename_->text().contains(QStringLiteral("RAINConc_Heavy Rain_NONE_NONE")), "the UCS name is previewed", dialog.rename_->text());
            window.applyMetadata({rain.fileId}, dialog.changes(), true);
            const QString renamed = QStringLiteral("RAINConc_Heavy Rain_NONE_NONE.wav");
            check(finds(QStringLiteral("uralita cat:RAINConc tag:keeper"), renamed), "edited metadata is searchable", status());
            const QString path = model.rowCount() > 0 ? QString::fromStdString(model.fileAt(0)->path) : QString();
            check(!QFile::exists(rainPath) && contents(path).contains(original.mid(12)), "the renamed file keeps its audio", path);
            check(stored(path).value(QLatin1String("description")).toString() == QStringLiteral("Lluvia sobre uralita"), "metadata is stored in the file");
            window.searchEdit_->clear();
            waitFor([&] { return settled() && window.scansRunning_ == 0 && model.rowCount() >= expected; }, 5'000);
        }

        const QString backup = scratch.filePath(QStringLiteral("copia ñ.sqlite"));
        window.onWorker([backup](LibraryWorker& w) { w.createBackup(backup); });
        check(waitFor([&] { return QFile::exists(backup) && status().contains(backup); }), "backup created", status());
        window.onWorker([id = rain.fileId](LibraryWorker& w) { w.editTag({id}, QStringLiteral("keeper"), false); });
        check(waitFor([&] { return !window.selects_.tags.contains(QStringLiteral("keeper")); }, 5'000), "tag removed", status());
        window.restoreBackup(backup);
        check(!window.centralWidget()->isEnabled(), "window waits for the restore");
        check(waitFor([&] { return window.selects_.tags.contains(QStringLiteral("keeper")); }), "backup restores annotations", status());
        check(waitFor([&] { return window.scansRunning_ == 0 && settled() && model.rowCount() > 0; }), "restored catalog browses", status());
        check(window.centralWidget()->isEnabled(), "window works after the restore");
        window.close();
    }
    {
        MainWindow reopened(data);
        check(reopened.libraries_.size() == 1, "libraries persist");
        reopened.searchEdit_->setText(QStringLiteral("tag:keeper"));
        check(waitFor([&] { return !reopened.browsing_ && reopened.resultsModel_->rowCount() == 1; }), "annotations persist", reopened.statusLabel_->text());
    }
    std::fprintf(stderr, failures ? "FAILED: %d checks\n" : "PASS: self-check complete\n", failures);
    return failures ? 1 : 0;
}

} // namespace ws::ui
