#include "PreviewPlayer.hpp"

#include <QUrl>
#include <algorithm>

namespace ws::ui {

PreviewPlayer::PreviewPlayer(QObject* parent) : QObject(parent) {
    player_.setAudioOutput(&audio_);
    audio_.setVolume(0.8f);

    connect(&player_, &QMediaPlayer::positionChanged, this, [this](qint64 pos) {
        const qint64 dur = player_.duration();
        if (dur <= 0) return;
        const double frac = std::clamp(static_cast<double>(pos) / static_cast<double>(dur), 0.0, 1.0);
        if (selection_ && frac >= selection_->second && player_.playbackState() == QMediaPlayer::PlayingState) {
            if (looping_) {
                player_.setPosition(static_cast<qint64>(selection_->first * static_cast<double>(dur)));
                return;
            }
            player_.pause();
            player_.setPosition(static_cast<qint64>(selection_->second * static_cast<double>(dur)));
        }
        emit playheadChanged(frac, pos, dur);
    });

    connect(&player_, &QMediaPlayer::playbackStateChanged, this, [this](QMediaPlayer::PlaybackState state) {
        emit playingChanged(state == QMediaPlayer::PlayingState);
        if (state == QMediaPlayer::StoppedState && looping_ && !selection_ && !currentPath_.isEmpty()) {
            player_.setPosition(0);
            player_.play();
        }
    });
}

void PreviewPlayer::load(const QString& filePath, bool autoplay) {
    if (currentPath_ == filePath) {
        if (autoplay) playFromSelectionStart();
        return;
    }
    currentPath_ = filePath;
    selection_.reset();
    player_.stop();
    player_.setSource(QUrl::fromLocalFile(filePath));
    if (autoplay) player_.play();
}

void PreviewPlayer::togglePlayPause() {
    if (currentPath_.isEmpty()) return;
    if (player_.playbackState() == QMediaPlayer::PlayingState) {
        player_.pause();
    } else {
        if (selection_ && player_.duration() > 0) {
            const double frac = static_cast<double>(player_.position()) / static_cast<double>(player_.duration());
            if (frac < selection_->first || frac >= selection_->second) {
                player_.setPosition(static_cast<qint64>(selection_->first * static_cast<double>(player_.duration())));
            }
        }
        player_.play();
    }
}

void PreviewPlayer::playFromSelectionStart() {
    if (currentPath_.isEmpty()) return;
    const qint64 dur = player_.duration();
    if (dur > 0) {
        const double start = selection_ ? selection_->first : 0.0;
        player_.setPosition(static_cast<qint64>(start * static_cast<double>(dur)));
    }
    player_.play();
}

void PreviewPlayer::stop() {
    player_.stop();
    currentPath_.clear();
    selection_.reset();
}

void PreviewPlayer::seek(double fraction) {
    const qint64 dur = player_.duration();
    if (dur <= 0) return;
    const qint64 target = static_cast<qint64>(std::clamp(fraction, 0.0, 1.0) * static_cast<double>(dur));
    player_.setPosition(target);
    emit playheadChanged(std::clamp(fraction, 0.0, 1.0), target, dur);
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
    return player_.playbackState() == QMediaPlayer::PlayingState;
}

qint64 PreviewPlayer::durationMs() const {
    return player_.duration();
}

} // namespace ws::ui
