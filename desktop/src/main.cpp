#include "MainWindow.hpp"
#include "SelfCheck.hpp"

#include <QApplication>
#include <QCommandLineParser>
#include <QDir>
#include <QIcon>
#include <QLockFile>
#include <QMessageBox>
#include <QPalette>
#include <QStandardPaths>

int main(int argc, char* argv[]) {
    QApplication app(argc, argv);
#ifdef Q_OS_MACOS
    // A development build must never share data with the native macOS app.
    app.setApplicationName(QStringLiteral("WaveSearch Qt Development"));
#else
    app.setApplicationName(QStringLiteral("WaveSearch"));
#endif
    app.setApplicationVersion(QStringLiteral(WAVESEARCH_VERSION));
    app.setDesktopFileName(QStringLiteral("io.github.43curious.WaveSearch"));
    app.setWindowIcon(QIcon(QStringLiteral(":/icons/wavesearch.png")));

    // Match the macOS default Rose accent (#ed5487).
    QPalette pal = app.palette();
    const QColor rose(0xed, 0x54, 0x87);
    pal.setColor(QPalette::Highlight, rose);
    pal.setColor(QPalette::HighlightedText, Qt::white);
    pal.setColor(QPalette::Link, rose);
    app.setPalette(pal);

    QCommandLineParser parser;
    parser.addHelpOption();
    parser.addVersionOption();
    const QCommandLineOption selfCheck(QStringLiteral("self-check"),
                                       QStringLiteral("Exercise the app with disposable data and the audio in <fixtures>, then exit."), QStringLiteral("fixtures"));
    const QCommandLineOption screenshot(QStringLiteral("screenshot"), QStringLiteral("Save the self-check window to <file>."), QStringLiteral("file"));
    parser.addOptions({selfCheck, screenshot});
    parser.process(app);
    if (parser.isSet(selfCheck)) return ws::ui::SelfCheck::run(parser.value(selfCheck), parser.value(screenshot));

    QString dataDir = qEnvironmentVariable("WAVESEARCH_DATA_DIR");
    if (dataDir.isEmpty()) dataDir = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + u'/' + app.applicationName();
    QDir().mkpath(dataDir);
    QLockFile lock(QDir(dataDir).filePath(QStringLiteral("wavesearch.lock")));
    lock.setStaleLockTime(0); // Only a dead process makes it stale.
    if (!lock.tryLock(100)) {
        const bool running = lock.error() == QLockFile::LockFailedError;
        QMessageBox::information(nullptr, QStringLiteral("WaveSearch"),
                                 running ? QObject::tr("WaveSearch is already running.") : QObject::tr("WaveSearch cannot write to %1").arg(QDir::toNativeSeparators(dataDir)));
        return 1;
    }

    ws::ui::MainWindow window(dataDir);
    window.show();
    return app.exec();
}
