#include "ModelInstaller.hpp"

#include <QCryptographicHash>
#include <QDir>
#include <QEventLoop>
#include <QFile>
#include <QFileInfo>
#include <QNetworkAccessManager>
#include <QNetworkReply>
#include <QProcess>
#include <QStorageInfo>
#include <QSysInfo>
#include <QTimer>
#include <QUuid>

namespace ws::ui {

namespace {
constexpr qint64 kNeededBytes = 1'500'000'000; // Both the archive and what it unpacks to.

QString temporaryName(const QString& prefix) {
    return prefix + QUuid::createUuid().toString(QUuid::WithoutBraces);
}
} // namespace

ModelPlan ModelPlan::pinned() {
    const QString version = QStringLiteral("1.32.0");
    const QString cpu = QSysInfo::buildCpuArchitecture();
    const bool arm = cpu == QStringLiteral("arm64");
    QString name, archive;
    QByteArray sha;
    [[maybe_unused]] QString library = QStringLiteral("lib/libonnxruntime.so");
#if defined(Q_OS_WIN)
    name = arm ? QStringLiteral("onnxruntime-win-arm64-") : QStringLiteral("onnxruntime-win-x64-");
    sha = arm ? "5eacf4eb3bee0cc99e280ddef563c90c561de61b1e08809fe648922326e3ce50"
              : "aaa1d04fcf86bd31e84b90bc0cbde80e632bd0720dcc5d8ba05c4fe45c09d127";
    archive = QStringLiteral(".zip");
    library = QStringLiteral("lib/onnxruntime.dll");
#elif defined(Q_OS_LINUX)
    name = arm ? QStringLiteral("onnxruntime-linux-aarch64-") : QStringLiteral("onnxruntime-linux-x64-");
    sha = arm ? "81a46251dd90da4122f4b9ceb4433f836fbc79ee1eddffca7c09033af81a1939"
              : "bb169b7e374731730d2ae406fb39de7be4b315f413a9132efe896261c31bb503";
    archive = QStringLiteral(".tgz");
#else // Development builds; the native macOS app has its own installer.
    if (!arm) return {};
    name = QStringLiteral("onnxruntime-osx-arm64-");
    sha = "8ddca23f532b9d4fbb279ba9b08dab6c0ac94fdc9aec2eb44a1db7049216c043";
    archive = QStringLiteral(".tgz");
    library = QStringLiteral("lib/libonnxruntime.dylib");
#endif
    if (!arm && cpu != QStringLiteral("x86_64")) return {};
    name += version;
    const QString base = QStringLiteral("https://huggingface.co/muzaiten/clap-htsat-base-onnx/resolve/d4d4372c9894b975ec118589b4f4328103796e15/");
    const auto model = [&](const char* file, const char* digest, qint64 maximum) {
        const QString path = QString::fromLatin1(file);
        return ModelArtifact{QStringLiteral("model/") + path, QUrl(base + path), digest, maximum};
    };
    ModelPlan plan;
    plan.files = {
        model("manifest.json", "520b7ae740d9b634680c1f1af0735ca227b2fc80c9c33c006f53f1b8242ea83e", 65'536),
        model("audio.onnx", "9533ed823c150fb13c91ecd7359aa3bff1aa6da7b44099a21ccea10c0adba2d6", 285'177'239),
        model("text.onnx", "069e323e309284ae9aca6587b884afcd38f943fa1cba260823f4673b18f09a26", 501'450'229),
        model("tokenizer.json", "2bb1a22cfbe25b8e5a232b7fc4d7fc5073923b45724a5f813b00811bb6620f66", 3'558'642),
        {QStringLiteral("runtime") + archive,
         QUrl(QStringLiteral("https://github.com/microsoft/onnxruntime/releases/download/v%1/%2%3").arg(version, name, archive)), sha, 160 * 1024 * 1024},
    };
    plan.runtimeLibrary = name + u'/' + library;
    plan.runtimeVersion = version;
    return plan;
}

ModelInstaller::ModelInstaller(const QString& dataDir, ModelPlan plan, QObject* parent)
    : QObject(parent), dataDir_(dataDir), plan_(std::move(plan)) {}

ModelInstaller::~ModelInstaller() { stop(); }

bool ModelInstaller::isInstalled() const {
    const QDir bundle(dataDir_ + QStringLiteral("/wavesearch-clap"));
    return bundle.exists(QStringLiteral("model/manifest.json")) && bundle.exists(plan_.runtimeLibrary);
}

void ModelInstaller::install() {
    if (thread_ || !isSupported()) return;
    cancelled_ = false;
    thread_.reset(QThread::create([this] {
        const QString problem = run();
        QMetaObject::invokeMethod(this, [this, problem] {
            if (!thread_) return; // stop() already waited for it.
            thread_->wait();
            thread_.reset();
            emit finished(problem.isEmpty() && !cancelled_, cancelled_ ? QString() : problem);
        });
    }));
    thread_->start(QThread::LowPriority);
}

void ModelInstaller::cancel() { cancelled_ = true; }

void ModelInstaller::stop() {
    if (!thread_) return;
    cancel();
    thread_->wait();
    thread_.reset();
}

QString ModelInstaller::verify(const ModelArtifact& artifact, const QString& path) {
    QFile file(path);
    if (!QFileInfo(path).isFile() || !file.open(QIODevice::ReadOnly) || file.size() > artifact.maximumBytes)
        return tr("%1 is missing or damaged").arg(artifact.path);
    QCryptographicHash hash(QCryptographicHash::Sha256);
    while (!file.atEnd()) {
        if (cancelled_) return tr("Cancelled");
        const QByteArray part = file.read(1024 * 1024);
        if (part.isEmpty()) return tr("Could not read %1: %2").arg(artifact.path, file.errorString());
        hash.addData(part);
    }
    return hash.result().toHex() == artifact.sha256 ? QString() : tr("%1 did not pass its integrity check. Try again.").arg(artifact.path);
}

QString ModelInstaller::download(const ModelArtifact& artifact, const QString& target) {
    QFile file(target);
    if (!file.open(QIODevice::WriteOnly | QIODevice::NewOnly)) return tr("Could not write %1: %2").arg(target, file.errorString());
    const QString step = tr("Downloading %1").arg(QFileInfo(artifact.path).fileName());
    emit progressed(step, 0, artifact.maximumBytes);

    QNetworkAccessManager network;
    QNetworkRequest request(artifact.url);
    request.setAttribute(QNetworkRequest::RedirectPolicyAttribute, QNetworkRequest::NoLessSafeRedirectPolicy);
    request.setTransferTimeout(60'000); // Without any data.
    const std::unique_ptr<QNetworkReply> reply(network.get(request));
    QEventLoop loop;
    QString problem;
    qint64 written = 0, reported = 0;
    connect(reply.get(), &QNetworkReply::readyRead, &loop, [&] {
        const QByteArray part = reply->readAll();
        written += part.size();
        if (written > artifact.maximumBytes) problem = tr("%1 is larger than expected").arg(artifact.path);
        else if (file.write(part) != part.size()) problem = tr("Could not write %1: %2").arg(target, file.errorString());
        if (!problem.isEmpty()) return reply->abort();
        if (written - reported < 1024 * 1024) return;
        reported = written;
        const qint64 length = reply->header(QNetworkRequest::ContentLengthHeader).toLongLong();
        emit progressed(step, written, length > 0 ? length : artifact.maximumBytes);
    });
    connect(reply.get(), &QNetworkReply::finished, &loop, &QEventLoop::quit);
    QTimer poll;
    connect(&poll, &QTimer::timeout, &loop, [&] { if (cancelled_) reply->abort(); });
    poll.start(100);
    if (!reply->isFinished()) loop.exec();
    if (cancelled_) return tr("Cancelled");
    if (!problem.isEmpty()) return problem;
    if (reply->error() != QNetworkReply::NoError) return tr("Could not download %1: %2").arg(QFileInfo(artifact.path).fileName(), reply->errorString());
    const QByteArray rest = reply->readAll();
    if (file.write(rest) != rest.size() || !file.flush()) return tr("Could not write %1: %2").arg(target, file.errorString());
    file.close();
    emit progressed(tr("Checking %1").arg(QFileInfo(artifact.path).fileName()), 0, 0);
    return verify(artifact, target);
}

QString ModelInstaller::run() {
    const QDir data(dataDir_);
    const QString bundle = data.filePath(QStringLiteral("wavesearch-clap"));
    if (isInstalled()) {
        emit progressed(tr("Checking the installed files"), 0, 0);
        bool intact = true;
        for (size_t i = 0; intact && i + 1 < plan_.files.size(); ++i)
            intact = verify(plan_.files[i], bundle + u'/' + plan_.files[i].path).isEmpty();
        if (cancelled_) return tr("Cancelled");
        if (intact) return {};
    }
    const QStorageInfo storage(dataDir_);
    if (storage.isValid() && storage.bytesAvailable() >= 0 && storage.bytesAvailable() < kNeededBytes)
        return tr("Semantic search needs 1.5 GB of free disk space");

    const QString stage = data.filePath(temporaryName(QStringLiteral(".wavesearch-clap-")));
    struct Cleanup {
        QString path;
        ~Cleanup() { if (!path.isEmpty()) QDir(path).removeRecursively(); }
    } cleanup{stage};
    if (!QDir().mkpath(stage + QStringLiteral("/model"))) return tr("Could not create %1").arg(QDir::toNativeSeparators(stage));
    for (const auto& artifact : plan_.files) {
        if (const QString problem = download(artifact, stage + u'/' + artifact.path); !problem.isEmpty()) return problem;
    }

    emit progressed(tr("Unpacking"), 0, 0);
    const QString archive = stage + u'/' + plan_.files.back().path;
    QProcess tar;
    tar.setWorkingDirectory(stage);
#ifdef Q_OS_WIN
    // Part of Windows since 2018. Its bsdtar also reads zip files.
    tar.setProgram(qEnvironmentVariable("SystemRoot", QStringLiteral("C:\\Windows")) + QStringLiteral("\\System32\\tar.exe"));
#else
    tar.setProgram(QStringLiteral("tar"));
#endif
    tar.setArguments({QStringLiteral("-xf"), QFileInfo(archive).fileName()});
    tar.start();
    if (!tar.waitForStarted() || !tar.waitForFinished(300'000) || tar.exitStatus() != QProcess::NormalExit || tar.exitCode() != 0) {
        tar.kill();
        tar.waitForFinished();
        return tr("Could not unpack ONNX Runtime: %1").arg(QString::fromLocal8Bit(tar.readAllStandardError()).trimmed());
    }
    if (cancelled_) return tr("Cancelled");
    if (!QFileInfo(stage + u'/' + plan_.runtimeLibrary).isFile()) return tr("The ONNX Runtime archive has an unexpected layout");
    QFile::remove(archive);

    // Keep a replaced installation until the new one is in place, and afterwards.
    const QString previous = data.filePath(temporaryName(QStringLiteral("wavesearch-clap.previous-")));
    const bool replaces = QFileInfo::exists(bundle);
    if (replaces && !QDir().rename(bundle, previous)) return tr("Could not replace the damaged installation. Restart WaveSearch and try again.");
    if (!QDir().rename(stage, bundle)) {
        if (replaces) QDir().rename(previous, bundle);
        return tr("Could not put the installation in place");
    }
    cleanup.path.clear();
    return {};
}

} // namespace ws::ui
