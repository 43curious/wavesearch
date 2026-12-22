#include "app.h"
#include "interface.h"
#include "selfcheck.h"

#include <QDir>
#include <QGuiApplication>
#include <QIcon>
#include <QLockFile>
#include <QLoggingCategory>
#include <QQmlApplicationEngine>
#include <QQmlContext>
#include <QQuickStyle>
#include <QStandardPaths>
#include <QTranslator>
#include <cstdio>

void loadInterface(QQmlApplicationEngine &engine, App &app)
{
    engine.rootContext()->setContextProperty(QStringLiteral("App"), &app);
    engine.loadFromModule("WaveSearch", "Main");
}

static int showProblem(const QString &message)
{
    QQmlApplicationEngine engine;
    engine.setInitialProperties({{QStringLiteral("message"), message}});
    engine.loadFromModule("WaveSearch", "Problem");
    return engine.rootObjects().isEmpty() ? 1 : (QGuiApplication::exec(), 1);
}

int main(int argc, char **argv)
{
    QGuiApplication application(argc, argv);
#ifdef Q_OS_MACOS
    // Never share data with the native macOS app.
    QGuiApplication::setApplicationName(QStringLiteral("WaveSearch Qt Development"));
#else
    QGuiApplication::setApplicationName(QStringLiteral("WaveSearch"));
#endif
    QGuiApplication::setApplicationDisplayName(QStringLiteral("WaveSearch"));
    QGuiApplication::setApplicationVersion(QStringLiteral(WAVESEARCH_VERSION));
    QGuiApplication::setDesktopFileName(QStringLiteral("io.github.43curious.WaveSearch"));
    QGuiApplication::setWindowIcon(QIcon(QStringLiteral(":/icons/wavesearch.png")));
    QQuickStyle::setStyle(QStringLiteral("Fusion"));

    QLoggingCategory::setFilterRules(QStringLiteral("qt.multimedia.*.info=false\nqt.multimedia.*.debug=false"));

    const QStringList arguments = QGuiApplication::arguments();
    if (arguments.contains(QStringLiteral("--version"))) {
        std::printf("WaveSearch %s\n", WAVESEARCH_VERSION);
        return 0;
    }
    // English carries only plural forms and is the fallback for other languages.
    QTranslator english, translator;
    if (english.load(QStringLiteral(":/i18n/wavesearch_en"))) QGuiApplication::installTranslator(&english);
    if (translator.load(QLocale(), QStringLiteral("wavesearch"), QStringLiteral("_"), QStringLiteral(":/i18n"))) QGuiApplication::installTranslator(&translator);

    if (const qsizetype at = arguments.indexOf(QStringLiteral("--self-check")); at > 0) {
        const QString fixtures = arguments.value(at + 1);
        const qsizetype shot = arguments.indexOf(QStringLiteral("--screenshot"));
        return runSelfCheck(fixtures.startsWith(u"--") ? QString() : fixtures, shot > 0 ? arguments.value(shot + 1) : QString());
    }

    QString dataDir = qEnvironmentVariable("WAVESEARCH_DATA_DIR");
    if (dataDir.isEmpty()) dataDir = QStandardPaths::writableLocation(QStandardPaths::AppLocalDataLocation);
    if (!QDir().mkpath(dataDir)) return showProblem(QGuiApplication::translate("main", "The data folder could not be created: %1").arg(dataDir));
    // One process owns a catalog at a time.
    QLockFile lock(dataDir + QStringLiteral("/wavesearch.lock"));
    lock.setStaleLockTime(0);
    if (!lock.tryLock(200)) return showProblem(QGuiApplication::translate("main", "WaveSearch is already running."));

    App app(dataDir);
    QString error;
    if (!app.open(&error)) return showProblem(error);
    QQmlApplicationEngine engine;
    loadInterface(engine, app);
    return engine.rootObjects().isEmpty() ? 1 : QGuiApplication::exec();
}
