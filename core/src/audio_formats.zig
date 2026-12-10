//! The one list of audio extensions the core scans, and which of them it
//! decodes itself. Everything else that names formats derives from `table`.
const std = @import("std");

pub const Metadata = enum {
    /// RIFF/RF64/Wave64 descriptive chunks (`wav_metadata`).
    wav_chunks,
    /// Container sniffed from its bytes (`compressed_metadata`, including AIFF).
    sniff,
    /// MPEG audio frames and ID3 tags (`compressed_metadata`).
    mp3,
};

pub const Format = struct {
    /// Lowercase, with the leading dot.
    extension: []const u8,
    /// Decoded by the core; otherwise hosts supply decoded PCM.
    core_decoded: bool,
    metadata: Metadata,
};

pub const table = [_]Format{
    .{ .extension = ".wav", .core_decoded = true, .metadata = .wav_chunks },
    .{ .extension = ".w64", .core_decoded = true, .metadata = .wav_chunks },
    .{ .extension = ".aiff", .core_decoded = true, .metadata = .sniff },
    .{ .extension = ".aif", .core_decoded = true, .metadata = .sniff },
    .{ .extension = ".aifc", .core_decoded = true, .metadata = .sniff },
    .{ .extension = ".mp3", .core_decoded = false, .metadata = .mp3 },
    .{ .extension = ".flac", .core_decoded = false, .metadata = .sniff },
    .{ .extension = ".ogg", .core_decoded = false, .metadata = .sniff },
    .{ .extension = ".m4a", .core_decoded = false, .metadata = .sniff },
};

/// The scanned format of `path`, matched by its extension (ASCII case-insensitive).
pub fn forPath(path: []const u8) ?Format {
    for (table) |format| {
        if (std.ascii.endsWithIgnoreCase(path, format.extension)) return format;
    }
    return null;
}

/// Matches a `format:` filter value with or without its dot.
pub fn forName(name: []const u8) ?Format {
    const bare = if (name.len > 0 and name[0] == '.') name[1..] else name;
    if (bare.len == 0) return null;
    for (table) |format| {
        if (std.ascii.eqlIgnoreCase(bare, format.extension[1..])) return format;
    }
    return null;
}

pub fn isCoreDecodedPath(path: []const u8) bool {
    return if (forPath(path)) |format| format.core_decoded else false;
}

/// SQL boolean over `f.path` equal to `isCoreDecodedPath`. SQLite `lower()`
/// is ASCII-only, like `std.ascii`.
pub const core_decoded_path_sql = blk: {
    var sql: []const u8 = "(";
    var first = true;
    for (1..8) |len| {
        var list: []const u8 = "";
        for (table) |format| {
            if (!format.core_decoded or format.extension.len != len) continue;
            list = list ++ (if (list.len == 0) "" else ",") ++ "'" ++ format.extension ++ "'";
        }
        if (list.len == 0) continue;
        sql = sql ++ (if (first) "" else " OR ") ++ std.fmt.comptimePrint("lower(substr(f.path,-{d})) IN (", .{len}) ++ list ++ ")";
        first = false;
    }
    break :blk sql ++ ")";
};

test "core-decoded SQL matches the table" {
    try std.testing.expectEqualStrings(
        "(lower(substr(f.path,-4)) IN ('.wav','.w64','.aif') OR lower(substr(f.path,-5)) IN ('.aiff','.aifc'))",
        core_decoded_path_sql,
    );
    try std.testing.expect(isCoreDecodedPath("/a/B.W64"));
    try std.testing.expect(isCoreDecodedPath("x.AIFC"));
    try std.testing.expect(!isCoreDecodedPath("x.flac"));
    try std.testing.expect(!isCoreDecodedPath("wav"));
    try std.testing.expectEqual(Metadata.mp3, forName("MP3").?.metadata);
    try std.testing.expectEqualStrings(".aif", forName(".aif").?.extension);
    try std.testing.expect(forName("") == null);
}
