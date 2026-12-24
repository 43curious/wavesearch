#include "PreviewPlayer.hpp"

#include "PitchShift.hpp"

#include <QFileInfo>
#include <QUrl>
#include <QtEndian>
#include <algorithm>
#include <bit>

namespace ws::ui {

namespace {
// 128 MiB of Float32: about six minutes of 48 kHz stereo.
constexpr qsizetype kPitchSampleLimit = 32 * 1024 * 1024;

QByteArray floatWav(const std::vector<float>& samples, const PcmInfo& info) {
    QByteArray wav;
    const auto dataBytes = static_cast<quint32>(samples.size() * sizeof(float));
    wav.reserve(static_cast<qsizetype>(dataBytes) + 44);
    const auto put = [&](quint32 value, int bytes) {
        for (int i = 0; i < bytes; ++i) wav.append(static_cast<char>(value >> (8 * i)));
    };
    const auto channels = static_cast<quint32>(info.channels), rate = static_cast<quint32>(info.sampleRate);
    wav.append("RIFF");
    put(36 + dataBytes, 4);
    wav.append("WAVEfmt ");
    put(16, 4);
    put(3, 2); // IEEE float
    put(channels, 2);
    put(rate, 4);
    put(rate * channels * 4, 4);
    put(channels * 4, 2);
    put(32, 2);
    wav.append("data");
    put(dataBytes, 4);
    if constexpr (std::endian::native == std::endian::little) {
        wav.append(reinterpret_cast<const char*>(samples.data()), dataBytes);
    } else {
        for (const float sample : samples) put(std::bit_cast<quint32>(sample), 4);
    }
    return wav;
}
} // namespace

PreviewPlayer::PreviewPlayer(QObject* parent) : QObject(parent) {
    player_.setAudioOutput(&audio_);
    player_.setPitchCompensation(true);
    audio_.setVolume(0.8f);
    transport_.setInterval(10);
    transport_.setTimerType(Qt::PreciseTimer);
    connect(&transport_, &QTimer::timeout, this, &PreviewPlayer::tick);

    connect(&player_, &QMediaPlayer::playingChanged, this, [this](bool playing) {
        if (playing) {
            transport_.start();
        } else {
            transport_.stop();
        }
        emit playingChanged(playing);
        emit playheadChanged(progress(), player_.position(), player_.duration());
    });
    connect(&player_, &QMediaPlayer::durationChanged, this,
            [this](qint64 duration) { emit playheadChanged(progress(), player_.position(), duration); });
    connect(&player_, &QMediaPlayer::errorOccurred, this,
            [this](QMediaPlayer::Error, const QString& message) { emit failed(message); });
    connect(&player_, &QMediaPlayer::mediaStatusChanged, this, [this](QMediaPlayer::MediaStatus status) {
        if (status == QMediaPlayer::LoadedMedia) {
            if (resumeAtMs_ > 0) player_.setPosition(std::exchange(resumeAtMs_, 0));
            if (std::exchange(playWhenLoaded_, false)) player_.play();
        }
        if (status == QMediaPlayer::EndOfMedia && looping_) playFromSelectionStart();
    });
}

PreviewPlayer::~PreviewPlayer() {
    stopAnalysis();
    player_.stop();
}

void PreviewPlayer::cancel(Token& token) {
    if (token) *token = true;
    token.reset();
}

void PreviewPlayer::stopAnalysis() {
    cancel(fileToken_);
    cancel(pitchToken_);
    analysis_.drain();
    rendering_.drain();
    setAnalyzing(false);
}

void PreviewPlayer::setAnalyzing(bool analyzing) {
    if (analyzing_ == analyzing) return;
    analyzing_ = analyzing;
    emit analyzingChanged(analyzing);
}

void PreviewPlayer::clear() {
    cancel(fileToken_);
    cancel(pitchToken_);
    setAnalyzing(false);
    playWhenLoaded_ = false;
    resumeAtMs_ = 0;
    fileId_ = 0;
    currentPath_.clear();
    selection_.reset();
    hasSpectrogram_ = false;
    player_.stop();
    player_.setSource({});
    shifted_.reset();
    emit waveformChanged(nullptr);
    emit spectrogramChanged({});
    emit playheadChanged(0.0, 0, 0);
}

void PreviewPlayer::load(int fileId, const QString& filePath, bool autoplay) {
    if (fileId_ == fileId && currentPath_ == filePath) {
        if (autoplay) playFromSelectionStart();
        return;
    }
    clear();
    if (!QFileInfo(filePath).isFile()) {
        emit failed(tr("The file is not available. Its drive may be disconnected."));
        return;
    }
    fileId_ = fileId;
    currentPath_ = filePath;
    playWhenLoaded_ = autoplay;
    fileToken_ = std::make_shared<std::atomic<bool>>(false);
    if (semitones_ == 0.0) useSource({});
    else renderPitch();

    setAnalyzing(true);
    analysis_.post([this, fileId, filePath, token = fileToken_] {
        const auto publish = [&](WaveformPtr waveform, bool final, const QString& error) {
            QMetaObject::invokeMethod(this, [this, token, waveform, final, error] {
                if (*token) return;
                if (waveform) emit waveformChanged(waveform);
                if (final) setAnalyzing(false);
                if (!error.isEmpty()) emit failed(error);
            });
        };
        if (*token) return;
        if (auto detailed = cachedWaveform(fileId, true)) return publish(detailed, true, {});
        if (auto preview = cachedWaveform(fileId, false)) publish(preview, false, {});
        const auto outcome = analyzeWaveform(fileId, filePath, true, [&] { return token->load(); });
        publish(outcome.waveform, true, outcome.status == DecodeStatus::Failed ? outcome.error : QString());
    });
    if (spectrogramWanted_) requestSpectrogram();
}

void PreviewPlayer::setSpectrogramWanted(bool wanted) {
    spectrogramWanted_ = wanted;
    if (wanted && !hasSpectrogram_ && !currentPath_.isEmpty()) requestSpectrogram();
}

void PreviewPlayer::requestSpectrogram() {
    hasSpectrogram_ = true;
    analysis_.post([this, path = currentPath_, token = fileToken_] {
        if (*token) return;
        const QImage image = analyzeSpectrogram(path, [&] { return token->load(); });
        QMetaObject::invokeMethod(this, [this, token, image] {
            if (!*token) emit spectrogramChanged(image);
        });
    });
}

void PreviewPlayer::setPitch(double semitones) {
    semitones = std::clamp(semitones, -24.0, 24.0);
    if (semitones == semitones_) return;
    semitones_ = semitones;
    if (currentPath_.isEmpty()) return;
    cancel(pitchToken_);
    if (semitones_ == 0.0) useSource({});
    else renderPitch();
}

void PreviewPlayer::renderPitch() {
    cancel(pitchToken_);
    pitchToken_ = std::make_shared<std::atomic<bool>>(false);
    rendering_.post([this, path = currentPath_, semitones = semitones_, token = pitchToken_] {
        const auto cancelled = [&] { return token->load(); };
        if (cancelled()) return;
        PcmClip clip;
        const DecodeResult decoded = clip.open(path, cancelled, kPitchSampleLimit);
        QByteArray wav;
        QString problem;
        if (decoded.status == DecodeStatus::Failed) problem = decoded.error;
        else if (clip.samples().empty()) problem = tr("This sound is too long to change its pitch.");
        else {
            const auto shifted = ws::shiftPitch(clip.samples(), clip.info().channels, semitones, cancelled);
            if (!shifted.empty()) wav = floatWav(shifted, clip.info());
        }
        QMetaObject::invokeMethod(this, [this, token, wav, problem] {
            if (*token) return;
            if (!problem.isEmpty()) emit failed(problem);
            useSource(wav); // Falls back to the original pitch.
        });
    });
}

void PreviewPlayer::useSource(QByteArray wav) {
    if (player_.source().isValid() || shifted_) {
        playWhenLoaded_ = playWhenLoaded_ || player_.isPlaying();
        resumeAtMs_ = player_.position();
    }
    auto previous = std::move(shifted_); // The player may read it until the switch.
    if (wav.isEmpty()) {
        player_.setSource(QUrl::fromLocalFile(currentPath_));
    } else {
        shifted_ = std::make_unique<QBuffer>();
        shifted_->setData(wav);
        shifted_->open(QIODevice::ReadOnly);
        player_.setSourceDevice(shifted_.get(), QUrl(QStringLiteral("shifted.wav")));
    }
}

double PreviewPlayer::progress() const {
    const qint64 duration = player_.duration();
    return duration > 0 ? std::clamp(static_cast<double>(player_.position()) / static_cast<double>(duration), 0.0, 1.0) : 0.0;
}

void PreviewPlayer::tick() {
    const double at = progress();
    if (selection_ && at >= selection_->second) {
        if (looping_) return seek(selection_->first);
        player_.pause();
        return seek(selection_->second);
    }
    emit playheadChanged(at, player_.position(), player_.duration());
}

void PreviewPlayer::togglePlayPause() {
    if (currentPath_.isEmpty()) return;
    if (player_.isPlaying()) return player_.pause();
    if (player_.mediaStatus() == QMediaPlayer::NoMedia || player_.mediaStatus() == QMediaPlayer::LoadingMedia) {
        playWhenLoaded_ = !playWhenLoaded_;
        return;
    }
    if (selection_ && (progress() < selection_->first || progress() >= selection_->second)) seek(selection_->first);
    player_.play();
}

void PreviewPlayer::playFromSelectionStart() {
    if (currentPath_.isEmpty()) return;
    if (player_.mediaStatus() == QMediaPlayer::NoMedia || player_.mediaStatus() == QMediaPlayer::LoadingMedia) {
        playWhenLoaded_ = true;
        return;
    }
    seek(selection_ ? selection_->first : 0.0);
    player_.play();
}

void PreviewPlayer::seek(double fraction) {
    const qint64 duration = player_.duration();
    if (duration <= 0) return;
    const double at = std::clamp(fraction, 0.0, 1.0);
    const auto target = static_cast<qint64>(at * static_cast<double>(duration));
    player_.setPosition(target);
    emit playheadChanged(at, target, duration);
}

void PreviewPlayer::setVolume(double volume) {
    audio_.setVolume(static_cast<float>(std::clamp(volume, 0.0, 1.0)));
}

void PreviewPlayer::setPlaybackRate(double rate) {
    player_.setPlaybackRate(std::clamp(rate, 0.5, 2.0));
}

void PreviewPlayer::setLooping(bool looping) {
    looping_ = looping;
}

void PreviewPlayer::setSelection(std::optional<std::pair<double, double>> range) {
    selection_ = range;
}

bool PreviewPlayer::isPlaying() const {
    return player_.isPlaying();
}

qint64 PreviewPlayer::durationMs() const {
    return player_.duration();
}

} // namespace ws::ui
