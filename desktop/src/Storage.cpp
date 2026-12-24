#include "Storage.hpp"

#if defined(_WIN32)
#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>
#include <winioctl.h>

#include <vector>
#elif defined(__linux__)
#include <sys/stat.h>
#include <sys/sysmacros.h>

#include <filesystem>
#include <fstream>
#include <sstream>
#include <system_error>
#endif

namespace ws {

namespace {

#if defined(_WIN32)

bool solidState(const std::string& path) {
    const int length = MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, nullptr, 0);
    if (length <= 0) return false;
    std::vector<wchar_t> wide(static_cast<size_t>(length));
    MultiByteToWideChar(CP_UTF8, 0, path.c_str(), -1, wide.data(), length);
    // A mount point is never longer than the path itself plus a separator.
    std::vector<wchar_t> mount(wide.size() + MAX_PATH);
    if (!GetVolumePathNameW(wide.data(), mount.data(), static_cast<DWORD>(mount.size()))) return false;
    if (GetDriveTypeW(mount.data()) != DRIVE_FIXED) return false;
    wchar_t volume[64];
    if (!GetVolumeNameForVolumeMountPointW(mount.data(), volume, 64)) return false;
    std::wstring device(volume);
    if (!device.empty() && device.back() == L'\\') device.pop_back(); // Names the volume, not its root folder.
    // No access rights are needed to query properties.
    const HANDLE handle = CreateFileW(device.c_str(), 0, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING, 0, nullptr);
    if (handle == INVALID_HANDLE_VALUE) return false;
    STORAGE_PROPERTY_QUERY query{};
    query.PropertyId = StorageDeviceSeekPenaltyProperty;
    query.QueryType = PropertyStandardQuery;
    DEVICE_SEEK_PENALTY_DESCRIPTOR answer{};
    DWORD written = 0;
    const bool answered = DeviceIoControl(handle, IOCTL_STORAGE_QUERY_PROPERTY, &query, sizeof(query), &answer, sizeof(answer), &written, nullptr) != 0;
    CloseHandle(handle);
    return answered && written >= sizeof(answer) && !answer.IncursSeekPenalty;
}

#elif defined(__linux__)

/// mountinfo writes spaces and similar characters as octal escapes.
std::string unescaped(const std::string& field) {
    std::string out;
    for (size_t i = 0; i < field.size(); ++i) {
        if (field[i] == '\\' && i + 3 < field.size()) {
            out.push_back(static_cast<char>((field[i + 1] - '0') * 64 + (field[i + 2] - '0') * 8 + (field[i + 3] - '0')));
            i += 3;
        } else {
            out.push_back(field[i]);
        }
    }
    return out;
}

bool solidState(const std::string& path) {
    namespace fs = std::filesystem;
    std::error_code error;
    const std::string target = fs::canonical(path, error).string();
    if (error) return false;
    // The mount table names the drive even for Btrfs, whose files report a
    // device number that belongs to no block device.
    std::ifstream mounts("/proc/self/mountinfo");
    std::string line, source;
    size_t longest = 0;
    while (std::getline(mounts, line)) {
        std::istringstream fields(line);
        std::string skipped, mount, type, device;
        fields >> skipped >> skipped >> skipped >> skipped >> mount;
        while (fields >> skipped && skipped != "-") {}
        if (!(fields >> type >> device)) continue;
        mount = unescaped(mount);
        const bool holds = mount == "/" || target == mount || target.compare(0, mount.size() + 1, mount + "/") == 0;
        // Later entries cover earlier ones at the same mount point.
        if (!holds || mount.size() < longest) continue;
        longest = mount.size();
        source = unescaped(device);
    }
    struct stat info {};
    if (source.rfind("/dev/", 0) != 0 || stat(source.c_str(), &info) != 0 || !S_ISBLK(info.st_mode)) return false;
    const fs::path block = fs::canonical("/sys/dev/block/" + std::to_string(major(info.st_rdev)) + ":" + std::to_string(minor(info.st_rdev)), error);
    if (error) return false;
    // A partition has no queue of its own; the drive above it does.
    for (const fs::path& device : {block, block.parent_path()}) {
        std::ifstream rotational(device / "queue/rotational");
        int value = 1;
        if (rotational >> value) return value == 0;
    }
    return false;
}

#else

bool solidState(const std::string&) { return false; }

#endif

} // namespace

bool servesParallelReads(const std::string& path) noexcept {
    try {
        return solidState(path);
    } catch (...) {
        return false;
    }
}

} // namespace ws
