#include "PitchShift.hpp"

#include <cmath>
#include <cstdlib>
#include <iostream>
#include <vector>

namespace {

constexpr double kPi = 3.141592653589793;
constexpr int kRate = 48000;

#define WS_CHECK(expr) \
    do { \
        if (!(expr)) { \
            std::cerr << "FAIL at line " << __LINE__ << ": " << #expr << "\n"; \
            std::exit(1); \
        } \
    } while (false)

std::vector<float> stereoTone(double hertz, double seconds, float rightGain) {
    const auto frames = static_cast<size_t>(seconds * kRate);
    std::vector<float> audio(frames * 2);
    for (size_t i = 0; i < frames; ++i) {
        audio[i * 2] = static_cast<float>(0.5 * std::sin(2.0 * kPi * hertz * static_cast<double>(i) / kRate));
        audio[i * 2 + 1] = audio[i * 2] * rightGain;
    }
    return audio;
}

/// Amplitude of one frequency over the middle of a channel.
double level(const std::vector<float>& audio, int channel, double hertz) {
    const size_t frames = audio.size() / 2, from = frames / 4, to = frames * 3 / 4;
    double real = 0.0, imaginary = 0.0;
    for (size_t i = from; i < to; ++i) {
        const double phase = 2.0 * kPi * hertz * static_cast<double>(i) / kRate;
        real += audio[i * 2 + static_cast<size_t>(channel)] * std::cos(phase);
        imaginary += audio[i * 2 + static_cast<size_t>(channel)] * std::sin(phase);
    }
    return 2.0 * std::hypot(real, imaginary) / static_cast<double>(to - from);
}

} // namespace

int main() {
    for (const double semitones : {-24.0, -12.0, -7.0, 5.0, 12.0, 24.0}) {
        const auto source = stereoTone(1000.0, 1.0, -1.0f); // Antiphase stereo.
        const auto shifted = ws::shiftPitch(source, 2, semitones);
        const double expected = 1000.0 * std::pow(2.0, semitones / 12.0);
        WS_CHECK(shifted.size() == source.size());
        WS_CHECK(level(shifted, 0, expected) > 0.42 && level(shifted, 0, expected) < 0.55);
        WS_CHECK(level(shifted, 0, 1000.0) < 0.03);
        for (size_t i = 0; i < shifted.size(); i += 2) {
            WS_CHECK(std::isfinite(shifted[i]));
            WS_CHECK(std::abs(shifted[i] + shifted[i + 1]) < 1e-4f); // Still antiphase.
        }
    }
    for (const double speed : {0.5, 0.75, 1.5, 2.0}) {
        for (const double semitones : {0.0, 7.0}) {
            const auto source = stereoTone(1000.0, 1.0, 1.0f);
            const auto changed = ws::changeSpeedAndPitch(source, 2, speed, semitones);
            WS_CHECK(changed.size() == 2 * static_cast<size_t>(std::llround(kRate / speed)));
            const double heard = level(changed, 0, 1000.0 * std::pow(2.0, semitones / 12.0));
            WS_CHECK(heard > 0.42 && heard < 0.55);
        }
    }
    // Content that would pass Nyquist disappears instead of folding back.
    const auto high = ws::shiftPitch(stereoTone(15000.0, 1.0, 1.0f), 2, 12.0);
    WS_CHECK(level(high, 0, 18000.0) < 0.02);
    // A hit stays where it was.
    std::vector<float> hit(kRate * 2, 0.0f);
    for (size_t i = 0; i < 480; ++i) hit[(kRate / 2 + i) * 2] = static_cast<float>(std::sin(2.0 * kPi * 2000.0 * static_cast<double>(i) / kRate));
    const auto moved = ws::shiftPitch(hit, 2, 7.0);
    size_t loudest = 0;
    for (size_t i = 0; i < moved.size(); i += 2)
        if (std::abs(moved[i]) > std::abs(moved[loudest])) loudest = i;
    WS_CHECK(std::abs(static_cast<double>(loudest / 2) - kRate / 2.0) < kRate * 0.03);

    WS_CHECK(ws::shiftPitch({0.1f, 0.2f}, 1, 0.0) == std::vector<float>({0.1f, 0.2f}));
    WS_CHECK(ws::shiftPitch({0.1f, 0.2f, 0.3f}, 2, 3.0).empty());
    WS_CHECK(ws::shiftPitch({}, 1, 3.0).empty());
    WS_CHECK(ws::shiftPitch(hit, 2, std::nan("")).empty());
    WS_CHECK(ws::shiftPitch(hit, 2, 7.0, [] { return true; }).empty());
    std::cout << "PASS: pitch shift keeps length, timing and stereo phase\n";
    return 0;
}
