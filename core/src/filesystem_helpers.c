#include <stdint.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>

int ws_directory_identity(void *handle, uint64_t identity[2]) {
    BY_HANDLE_FILE_INFORMATION info;
    if (!GetFileInformationByHandle((HANDLE)handle, &info)) return -1;
    identity[0] = (uint64_t)info.dwVolumeSerialNumber;
    identity[1] = ((uint64_t)info.nFileIndexHigh << 32) | (uint64_t)info.nFileIndexLow;
    return 0;
}
#else
#include <sys/stat.h>

// Keep device/inode extraction portable across libc's differing stat layouts.
int ws_directory_identity(int descriptor, uint64_t identity[2]) {
    struct stat info;
    if (fstat(descriptor, &info) != 0) return -1;
    identity[0] = (uint64_t)info.st_dev;
    identity[1] = (uint64_t)info.st_ino;
    return 0;
}
#endif
