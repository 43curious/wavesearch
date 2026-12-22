#include "selfcheck.h"

#include "app.h"
#include "clips.h"
#include "interface.h"

#include <QDir>
#include <QElapsedTimer>
#include <QFile>
#include <QQmlApplicationEngine>
#include <QQuickItem>
#include <QQuickWindow>
#include <QTemporaryDir>
#include <QtMath>
#include <algorithm>
#include <cstdio>

namespace {

int failures = 0;

void check(bool passed, const char *what, const QString &detail = {})
{
    if (!passed) ++failures;
    std::fprintf(stderr, "%s: %s%s%s\n", passed ? "PASS" : "FAIL", what, detail.isEmpty() || passed ? "" : " — ", passed ? "" : qPrintable(detail));
}

bool waitFor(const std::function<bool()> &condition, int milliseconds = 20'000)
{
    QElapsedTimer timer;
    timer.start();
    while (!condition()) {
        if (timer.elapsed() > milliseconds) return false;
        QCoreApplication::processEvents(QEventLoop::AllEvents, 20);
        QThread::msleep(2);
    }
    return true;
}

bool writeTone(const QString &path, double seconds, double frequency)
{
    constexpr int rate = 48'000;
    const auto frames = quint32(seconds * rate);
    QByteArray bytes("RIFF");
    auto put = [&](quint32 value, int size) { for (int i = 0; i < size; ++i) bytes.append(char(value >> (8 * i))); };
    put(36 + frames * 4, 4);
    bytes.append("WAVEfmt ");
    put(16, 4); put(1, 2); put(2, 2); put(rate, 4); put(rate * 4, 4); put(4, 2); put(16, 2);
    bytes.append("data");
    put(frames * 4, 4);
    for (quint32 i = 0; i < frames; ++i) {
        // A sweep, because fingerprints need changing content.
        const double t = double(i) / rate;
        const auto sample = quint32(qint16(12'000 * qSin(2 * M_PI * (frequency + 900 * t) * t)));
        put(sample & 0xFFFF, 2);
        put(sample & 0xFFFF, 2);
    }
    QFile file(path);
    return file.open(QIODevice::WriteOnly) && file.write(bytes) == bytes.size();
}

} // namespace

int runSelfCheck(const QString &fixtures, const QString &screenshot)
{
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
    if (!fixtures.isEmpty()) {
        for (const QFileInfo &source : QDir(fixtures).entryInfoList({QStringLiteral("codec-*")}, QDir::Files))
            expected += QFile::copy(source.filePath(), root + u'/' + source.fileName()) ? 1 : 0;
        check(expected > 2, "fixtures found", fixtures);
    }

    {
        App app(data);
        QString error, lastNotice;
        QObject::connect(&app, &App::notice, [&](const QString &message) { lastNotice = message; });
        check(app.open(&error), "catalog opens", error);
        if (failures) return 1;

        QQmlApplicationEngine engine;
        QStringList warnings;
        QObject::connect(&engine, &QQmlEngine::warnings, [&](const QList<QQmlError> &list) { for (const QQmlError &w : list) warnings << w.toString(); });
        loadInterface(engine, app);
        auto *window = engine.rootObjects().isEmpty() ? nullptr : qobject_cast<QQuickWindow *>(engine.rootObjects().constFirst());
        check(window != nullptr, "interface loads", warnings.join(u'\n'));

        Library &library = *app.library();
        Results &results = *app.results();
        const auto indexed = [&] { return library.rowCount() == 1 && !library.scanning() ? library.data(library.index(0), Library::CountRole).toInt() : -1; };
        check(library.add(QUrl::fromLocalFile(root)), "library added", lastNotice);
        check(!library.add(QUrl::fromLocalFile(weather)), "overlapping library rejected");
        check(waitFor([&] { return indexed() == expected; }), "library scanned", QString::number(indexed()));

        const auto finds = [&](const QString &query, const QString &name) {
            results.setQuery(query);
            return waitFor([&] { return !results.searching() && results.count() > 0 && results.file(0)->name == name; }, 5'000);
        };
        check(finds(QStringLiteral("door"), QStringLiteral("Metal Door Slam.wav")), "text search");
        check(finds(QStringLiteral("path:weather >2s"), QStringLiteral("Heavy Rain.wav")), "path and duration operators");
        const SoundFile rain = results.count() ? *results.file(0) : SoundFile{};
        check(QFile::exists(rain.path), "result path opens", rain.path);

        results.toggleFavourite(0);
        results.addTag(0, QStringLiteral("keeper"));
        check(finds(QStringLiteral("tag:keeper"), rain.name), "tags are searchable");
        check(waitFor([&] { return results.data(results.index(0), Results::FavouriteRole).toBool(); }, 5'000), "favourite saved");

        Player &player = *app.player();
        app.select(0);
        check(waitFor([&] { return !player.analyzing() && player.waveform(); }), "waveform analyzed", player.error());
        check(player.waveform() && player.waveform()->channels == 2 && player.waveform()->lufs.has_value(), "stereo waveform with loudness");
        check(waitFor([&] { return player.duration() > 2'900 && player.duration() < 3'100; }), "preview loads", player.error());

        QString prepared;
        player.setRange(0.25, 0.5);
        app.prepareForEditor(player.file(), true, [&](const QString &path) { prepared = path; });
        check(prepared == rain.path, "imports keep the original in place", prepared);
        app.setCopyToExports(true);
        app.prepareForEditor(player.file(), true, [&](const QString &path) { prepared = path; });
        check(waitFor([&] { return prepared != rain.path; }), "range exported", lastNotice);
        PcmClip exported;
        const auto decoded = exported.open(prepared, [] { return false; });
        check(decoded.status == DecodeStatus::Ok && exported.info().frames == 36'000 && exported.info().channels == 2, "export has the exact range",
              QString::number(exported.info().frames));
        check(QFile::exists(rain.path), "source survives the export");

        app.setRefinementMode(int(WS_REFINEMENT_MODE_COMPLETE));
        const auto refined = [&] {
            const WSRefinementStatus &counts = app.refinementStatus().counts;
            return counts.acoustic_ready == expected && counts.waveform_ready >= expected && counts.acoustic_pending == 0;
        };
        check(waitFor(refined, 60'000), "background analysis covers every format", app.refinementTitle() + u'\n' + app.refinementDetail()
              + QStringLiteral("\nfailed: %1").arg(app.refinementStatus().counts.acoustic_failed));
        results.setQuery({});
        waitFor([&] { return !results.searching() && results.count() == expected; }, 5'000);
        check(results.count() == expected, "empty search browses the library", QString::number(results.count()));
        results.findSimilar(results.rowOf(rain.id));
        check(waitFor([&] { return !results.searching() && results.count() > 0; }, 5'000), "similar sounds", results.error());
        results.clearExample();

        if (auto *controls = window ? window->findChild<QQuickItem *>(QStringLiteral("playerControls")) : nullptr; controls) {
            const QSize size = window->size();
            window->resize(window->minimumSize());
            const auto fits = [&] {
                const QRectF bounds(0, 0, window->width(), window->height());
                return window->size() == window->minimumSize() && std::ranges::all_of(controls->childItems(), [&](QQuickItem *item) {
                    return !item->isVisible() || bounds.contains(item->mapRectToScene(item->boundingRect()));
                });
            };
            check(waitFor(fits, 2'000), "player controls fit the smallest window");
            window->resize(size);
        } else {
            check(false, "player controls fit the smallest window", QStringLiteral("not found"));
        }
        if (window && !screenshot.isEmpty()) {
            waitFor([&] { return !results.searching() && results.count() == expected; }, 5'000);
            waitFor([] { return false; }, 300);
            check(window->grabWindow().save(screenshot), "screenshot saved", screenshot);
        }

#if defined(Q_OS_LINUX) || defined(Q_OS_WIN)
        check(library.watchProblem().isEmpty(), "library is watched", library.watchProblem());
        QDir(root).mkpath(QStringLiteral("New/Deep"));
        writeTone(root + QStringLiteral("/New/Deep/Glass Break.wav"), 1.0, 700);
        check(waitFor([&] { return indexed() == expected + 1; }), "new file in a new folder appears", QString::number(indexed()));
        writeTone(root + QStringLiteral("/New/Deep/Glass Shatter.wav"), 1.0, 800);
        check(waitFor([&] { return indexed() == expected + 2; }), "later file in that folder appears", QString::number(indexed()));
        QFile::remove(root + QStringLiteral("/New/Deep/Glass Break.wav"));
        check(waitFor([&] { return indexed() == expected + 1; }), "deleted file disappears", QString::number(indexed()));
#endif
        check(warnings.isEmpty(), "interface has no warnings", warnings.join(u'\n'));
    }
    {
        App reopened(data);
        QString error;
        check(reopened.open(&error), "catalog reopens after shutdown", error);
        check(reopened.library()->rowCount() == 1, "libraries persist");
        reopened.results()->setQuery(QStringLiteral("tag:keeper"));
        check(waitFor([&] { return reopened.results()->count() == 1; }, 5'000), "annotations persist");
    }
    std::fprintf(stderr, failures ? "FAILED: %d checks\n" : "PASS: self-check complete\n", failures);
    return failures ? 1 : 0;
}
