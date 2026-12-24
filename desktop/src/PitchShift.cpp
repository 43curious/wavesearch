#include "PitchShift.hpp"

#include <algorithm>
#include <cmath>
#include <cstddef>

// WSOLA stretches the audio by the pitch ratio, then a band-limited resampler
// reads it back at that ratio, restoring the length and moving the pitch.
namespace ws {
namespace {

constexpr double kPi = 3.141592653589793;
constexpr std::ptrdiff_t kWindow = 2048;
constexpr std::ptrdiff_t kHop = kWindow / 2;
constexpr std::ptrdiff_t kSearch = 512;
constexpr std::ptrdiff_t kStride = 4; // The first, coarse search needs far less than full bandwidth.

std::vector<float> mixDown(const std::vector<float>& audio, std::ptrdiff_t frames, int channels) {
    std::vector<float> mono(static_cast<size_t>(frames));
    for (std::ptrdiff_t i = 0; i < frames; ++i) {
        // Alternating channel weights keep antiphase stereo from cancelling.
        float sum = 0.0f;
        for (int c = 0; c < channels; ++c)
            sum += audio[static_cast<size_t>(i * channels + c)] * (c % 2 == 0 ? 1.0f : 0.6f);
        mono[static_cast<size_t>(i)] = sum;
    }
    return mono;
}

std::vector<float> stretch(const std::vector<float>& audio, std::ptrdiff_t frames, int channels, double ratio,
                           const std::function<bool()>& cancelled) {
    const auto outFrames = static_cast<std::ptrdiff_t>(std::ceil(static_cast<double>(frames) * ratio)) + kWindow;
    std::vector<float> out(static_cast<size_t>(outFrames * channels), 0.0f);
    const std::vector<float> mono = mixDown(audio, frames, channels);
    const auto at = [&](std::ptrdiff_t i) { return i >= 0 && i < frames ? mono[static_cast<size_t>(i)] : 0.0f; };

    std::vector<float> fade(static_cast<size_t>(kWindow));
    for (std::ptrdiff_t i = 0; i < kWindow; ++i)
        fade[static_cast<size_t>(i)] = static_cast<float>(0.5 - 0.5 * std::cos(2.0 * kPi * static_cast<double>(i) / kWindow));

    std::ptrdiff_t source = -kHop; // Half a window early, so the first sample has full weight.
    int step = 0;
    for (std::ptrdiff_t target = -kHop; target < outFrames; target += kHop) {
        if (++step % 64 == 0 && cancelled()) return {};
        if (target > -kHop) {
            // Continue where the previous window would have, as closely as possible.
            const std::ptrdiff_t natural = source + kHop;
            const auto ideal = static_cast<std::ptrdiff_t>(std::llround(static_cast<double>(target) / ratio));
            double best = -2.0;
            std::ptrdiff_t bestOffset = 0;
            const auto consider = [&](std::ptrdiff_t offset, std::ptrdiff_t stride) {
                double dot = 0.0, energy = 1e-9, reference = 1e-9;
                for (std::ptrdiff_t i = 0; i < kHop; i += stride) {
                    const double a = at(natural + i), b = at(ideal + offset + i);
                    dot += a * b;
                    energy += b * b;
                    reference += a * a;
                }
                // Prefer the ideal position when candidates match equally well.
                const double score = dot / std::sqrt(energy * reference) - 1e-4 * static_cast<double>(std::abs(offset)) / kSearch;
                if (score > best) {
                    best = score;
                    bestOffset = offset;
                }
            };
            for (std::ptrdiff_t offset = -kSearch; offset <= kSearch; offset += kStride) consider(offset, kStride);
            // Then to the sample: repeated coarse splices would detune the audio.
            const std::ptrdiff_t coarse = bestOffset;
            best = -2.0;
            for (std::ptrdiff_t offset = coarse - kStride + 1; offset < coarse + kStride; ++offset) consider(offset, 1);
            source = ideal + bestOffset;
        }
        for (std::ptrdiff_t i = 0; i < kWindow; ++i) {
            const std::ptrdiff_t from = source + i, to = target + i;
            if (from < 0 || from >= frames || to < 0 || to >= outFrames) continue;
            for (int c = 0; c < channels; ++c)
                out[static_cast<size_t>(to * channels + c)] += audio[static_cast<size_t>(from * channels + c)] * fade[static_cast<size_t>(i)];
        }
    }
    return out;
}

std::vector<float> resample(const std::vector<float>& audio, std::ptrdiff_t outFrames, int channels, double ratio,
                            const std::function<bool()>& cancelled) {
    const auto frames = static_cast<std::ptrdiff_t>(audio.size()) / channels;
    const double cutoff = std::min(1.0, 1.0 / ratio); // Reading faster needs a lower limit to avoid aliasing.
    const auto half = static_cast<std::ptrdiff_t>(std::ceil(12.0 / cutoff));
    constexpr std::ptrdiff_t kPhases = 256;
    // One windowed sinc per fractional position.
    std::vector<float> kernels(static_cast<size_t>(kPhases * 2 * half));
    for (std::ptrdiff_t phase = 0; phase < kPhases; ++phase) {
        double sum = 0.0;
        float* kernel = kernels.data() + phase * 2 * half;
        for (std::ptrdiff_t tap = 0; tap < 2 * half; ++tap) {
            const double x = static_cast<double>(tap - half + 1) - static_cast<double>(phase) / kPhases;
            const double sinc = std::abs(x) < 1e-9 ? 1.0 : std::sin(kPi * cutoff * x) / (kPi * cutoff * x);
            const double weight = std::abs(x) >= static_cast<double>(half) ? 0.0 : sinc * (0.5 + 0.5 * std::cos(kPi * x / static_cast<double>(half)));
            kernel[tap] = static_cast<float>(weight);
            sum += weight;
        }
        for (std::ptrdiff_t tap = 0; tap < 2 * half; ++tap) kernel[tap] = static_cast<float>(kernel[tap] / sum);
    }
    std::vector<float> out(static_cast<size_t>(outFrames * channels));
    for (std::ptrdiff_t i = 0; i < outFrames; ++i) {
        if (i % 65536 == 0 && cancelled()) return {};
        const double position = static_cast<double>(i) * ratio;
        auto base = static_cast<std::ptrdiff_t>(position);
        auto phase = static_cast<std::ptrdiff_t>(std::llround((position - static_cast<double>(base)) * kPhases));
        if (phase == kPhases) {
            phase = 0;
            ++base;
        }
        const float* kernel = kernels.data() + phase * 2 * half;
        for (int c = 0; c < channels; ++c) {
            float sum = 0.0f;
            for (std::ptrdiff_t tap = 0; tap < 2 * half; ++tap) {
                const std::ptrdiff_t from = base + tap - half + 1;
                if (from >= 0 && from < frames) sum += audio[static_cast<size_t>(from * channels + c)] * kernel[tap];
            }
            out[static_cast<size_t>(i * channels + c)] = sum;
        }
    }
    return out;
}

} // namespace

std::vector<float> changeSpeedAndPitch(const std::vector<float>& interleaved, int channels, double speed, double semitones,
                                       const std::function<bool()>& cancelled) {
    if (channels <= 0 || interleaved.empty() || interleaved.size() % static_cast<size_t>(channels) != 0 ||
        !(std::abs(semitones) <= 24.0) || !(speed >= 0.5 && speed <= 2.0)) return {};
    if (semitones == 0.0 && speed == 1.0) return interleaved;
    const auto frames = static_cast<std::ptrdiff_t>(interleaved.size()) / channels;
    const auto outFrames = std::max<std::ptrdiff_t>(1, std::llround(static_cast<double>(frames) / speed));
    const double ratio = std::pow(2.0, semitones / 12.0);
    const auto stretched = stretch(interleaved, frames, channels, ratio / speed, cancelled);
    if (stretched.empty()) return {};
    return resample(stretched, outFrames, channels, ratio, cancelled);
}

std::vector<float> shiftPitch(const std::vector<float>& interleaved, int channels, double semitones,
                              const std::function<bool()>& cancelled) {
    return changeSpeedAndPitch(interleaved, channels, 1.0, semitones, cancelled);
}

} // namespace ws
