#pragma once

#include <functional>
#include <vector>

namespace ws {

/// Shifts interleaved audio by `semitones` (-24..24) without changing its
/// length. Channels share every splice, so the stereo image stays intact.
/// Returns an empty vector for invalid input or once `cancelled` returns true.
std::vector<float> shiftPitch(const std::vector<float>& interleaved, int channels, double semitones,
                              const std::function<bool()>& cancelled = [] { return false; });

/// Also plays `speed` times as fast (0.5..2), keeping the pitch independent of it.
std::vector<float> changeSpeedAndPitch(const std::vector<float>& interleaved, int channels, double speed, double semitones,
                                       const std::function<bool()>& cancelled = [] { return false; });

} // namespace ws
