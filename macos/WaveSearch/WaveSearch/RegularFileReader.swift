import Foundation
import Darwin

/// Nonblocking regular-file open and bounded reads so FIFOs or device nodes
/// cannot block verification, import, or shutdown.
nonisolated enum RegularFileReader {
    enum Error: Swift.Error {
        case invalidPath
        case notRegularFile
        case tooLarge
    }

    static func open(_ url: URL) throws -> (FileHandle, Int64) {
        try Task.checkCancellation()
        let descriptor = try url.withUnsafeFileSystemRepresentation { path in
            guard let path else { throw Error.invalidPath }
            return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // Inspect the opened descriptor so symlinks work without a path-check race.
        var info = Darwin.stat()
        guard Darwin.fstat(descriptor, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Error.notRegularFile }
        return (file, info.st_size)
    }

    static func read(_ url: URL, maxBytes: Int, chunkSize: Int = 64 * 1024) throws -> Data {
        let (file, size) = try open(url)
        defer { try? file.close() }
        guard size <= Int64(maxBytes) else { throw Error.tooLarge }
        var data = Data()
        while let part = try file.read(upToCount: min(chunkSize, maxBytes + 1 - data.count)), !part.isEmpty {
            try Task.checkCancellation()
            data.append(part)
            guard data.count <= maxBytes else { throw Error.tooLarge }
        }
        return data
    }
}
