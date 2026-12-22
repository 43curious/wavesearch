#include "player.h"

#include <QFileInfo>
#include <QLocale>
#include <QUrl>
#include <algorithm>

Player::Player(QObject *parent) : QObject(parent)
{
    media_.setAudioOutput(&output_);
    media_.setPitchCompensation(true);
    transport_.setInterval(10);
    transport_.setTimerType(Qt::PreciseTimer);
    connect(&transport_, &QTimer::timeout, this, &Player::enforceRange);
    connect(&media_, &QMediaPlayer::playingChanged, this, [this](bool playing) {
        if (playing) {
            transport_.start();
        } else {
            transport_.stop();
        }
        emit playingChanged();
    });
    connect(&media_, &QMediaPlayer::durationChanged, this, &Player::durationChanged);
    connect(&media_, &QMediaPlayer::errorOccurred, this, [this](QMediaPlayer::Error, const QString &message) { setError(message); });
    connect(&media_, &QMediaPlayer::mediaStatusChanged, this, [this](QMediaPlayer::MediaStatus status) {
        if (status == QMediaPlayer::LoadedMedia && std::exchange(playWhenLoaded_, false)) playFromStart();
        if (status == QMediaPlayer::EndOfMedia && loop_) playFromStart();
    });
}

Player::~Player() { stopAnalysis(); }

void Player::cancelAnalysis()
{
    if (cancelled_) *cancelled_ = true;
    cancelled_.reset();
}

void Player::stopAnalysis()
{
    cancelAnalysis();
    worker_.drain();
}

void Player::setError(const QString &error)
{
    if (error_ == error) return;
    error_ = error;
    emit errorChanged();
}

void Player::clear()
{
    cancelAnalysis();
    media_.stop();
    media_.setSource({});
    file_ = {};
    waveform_.reset();
    analyzing_ = false;
    setError({});
    clearRange();
    emit fileChanged();
    emit waveformChanged();
}

void Player::select(const SoundFile &file, bool autoplay)
{
    if (file.id == file_.id && file.path == file_.path) return;
    clear();
    file_ = file;
    emit fileChanged();
    if (!QFileInfo(file.path).isFile()) {
        setError(tr("The file is not available. Its drive may be disconnected."));
        return;
    }
    playWhenLoaded_ = autoplay;
    media_.setSource(QUrl::fromLocalFile(file.path));

    analyzing_ = true;
    cancelled_ = std::make_shared<std::atomic<bool>>(false);
    emit waveformChanged();
    worker_.post([this, file, cancelled = cancelled_] {
        auto publish = [&](WaveformPtr waveform, bool final, const QString &error) {
            QMetaObject::invokeMethod(this, [this, cancelled, waveform, final, error] {
                if (*cancelled) return;
                if (waveform) waveform_ = waveform;
                analyzing_ = !final;
                if (!error.isEmpty()) setError(error);
                emit waveformChanged();
            });
        };
        if (*cancelled) return;
        if (auto detailed = waveforms::cached(file.id, true)) return publish(detailed, true, {});
        if (auto preview = waveforms::cached(file.id, false)) publish(preview, false, {});
        const auto outcome = waveforms::analyze(file, true, [&] { return cancelled->load(); });
        publish(outcome.waveform, true, outcome.status == DecodeStatus::Failed ? outcome.error : QString());
    });
}

QString Player::loudness() const
{
    if (!waveform_) return {};
    const QLocale locale;
    QStringList parts;
    if (waveform_->lufs) parts << tr("%1 LUFS").arg(locale.toString(*waveform_->lufs, 'f', 1));
    if (waveform_->samplePeak) parts << tr("%1 dBFS peak").arg(locale.toString(*waveform_->samplePeak, 'f', 1));
    return parts.join(QStringLiteral(" · "));
}

void Player::setRate(qreal rate)
{
    media_.setPlaybackRate(std::clamp(rate, 0.5, 2.0));
    emit optionsChanged();
}

void Player::setKeepPitch(bool on)
{
    media_.setPitchCompensation(on);
    emit optionsChanged();
}

void Player::setVolume(qreal volume)
{
    output_.setVolume(float(std::clamp(volume, 0.0, 1.0)));
    emit optionsChanged();
}

qreal Player::progress() const { return media_.duration() > 0 ? qreal(media_.position()) / qreal(media_.duration()) : 0; }

void Player::seek(qreal fraction) { media_.setPosition(qint64(std::clamp(fraction, 0.0, 1.0) * qreal(media_.duration()))); }

void Player::nudge(int milliseconds) { media_.setPosition(std::clamp<qint64>(media_.position() + milliseconds, 0, media_.duration())); }

void Player::togglePlay()
{
    if (file_.id == 0) return;
    if (media_.isPlaying()) return media_.pause();
    if (hasRange() && (progress() < rangeStart_ || progress() >= rangeEnd_)) seek(rangeStart_);
    media_.play();
}

void Player::playFromStart()
{
    if (file_.id == 0) return;
    seek(hasRange() ? rangeStart_ : 0);
    media_.play();
}

void Player::enforceRange()
{
    if (!hasRange() || progress() < rangeEnd_) return;
    if (loop_) return seek(rangeStart_);
    media_.pause();
    seek(rangeEnd_);
}

void Player::setRange(qreal start, qreal end)
{
    rangeStart_ = std::clamp(std::min(start, end), 0.0, 1.0);
    rangeEnd_ = std::clamp(std::max(start, end), 0.0, 1.0);
    emit rangeChanged();
}

void Player::markIn()
{
    const qreal at = progress();
    setRange(at, hasRange() && rangeEnd_ > at ? rangeEnd_ : 1);
}

void Player::markOut()
{
    const qreal at = progress();
    if (at > 0) setRange(hasRange() && rangeStart_ < at ? rangeStart_ : 0, at);
}

void Player::clearRange()
{
    rangeStart_ = rangeEnd_ = 0;
    emit rangeChanged();
}
