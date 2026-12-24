#pragma once

#include <string>

namespace ws {

/// Whether the drive holding `path` (UTF-8, native separators) answers several
/// reads at once well, as solid-state drives do. Hard drives, network shares and
/// anything that cannot be identified return false: parallel scans slow them down.
bool servesParallelReads(const std::string& path) noexcept;

} // namespace ws
