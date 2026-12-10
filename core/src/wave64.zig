//! Sony Wave64 (`.w64`) container layout used by the shared chunk walker
//! (`wav_chunks.zig`). Wave64 is RIFF/WAVE with 16-byte GUID chunk IDs and 64-bit
//! little-endian sizes that include the 24-byte chunk header; chunks start
//! on 8-byte boundaries. The file starts with a 40-byte header: the `riff`
//! GUID, the 64-bit file size, then the `wave` GUID.
const std = @import("std");

pub const HEADER_LEN = 40;
pub const CHUNK_HEADER_LEN = 24;

/// Suffix of the GUIDs that wrap a RIFF FOURCC ({XXXXXXXX-ACF3-11D3-8CD1-00C04F8EDB8A}).
const fourcc_suffix = [12]u8{ 0xF3, 0xAC, 0xD3, 0x11, 0x8C, 0xD1, 0x00, 0xC0, 0x4F, 0x8E, 0xDB, 0x8A };

pub const riff_guid = [16]u8{ 'r', 'i', 'f', 'f', 0x2E, 0x91, 0xCF, 0x11, 0xA5, 0xD6, 0x28, 0xDB, 0x04, 0xC1, 0x00, 0x00 };
pub const list_guid = [16]u8{ 'l', 'i', 's', 't', 0x2F, 0x91, 0xCF, 0x11, 0xA5, 0xD6, 0x28, 0xDB, 0x04, 0xC1, 0x00, 0x00 };
pub const wave_guid = fourccGuid("wave");

pub fn fourccGuid(comptime id: *const [4]u8) [16]u8 {
    return id.* ++ fourcc_suffix;
}

/// Whether `header` (at least 40 bytes) starts a Wave64 WAVE file.
pub fn isHeader(header: []const u8) bool {
    return header.len >= HEADER_LEN and std.mem.eql(u8, header[0..16], &riff_guid) and std.mem.eql(u8, header[24..40], &wave_guid);
}

/// The RIFF chunk ID a Wave64 GUID stands for (`LIST` for the list GUID), or
/// null for GUIDs with no RIFF equivalent, which readers skip.
pub fn chunkId(guid: *const [16]u8) ?[4]u8 {
    if (std.mem.eql(u8, guid, &list_guid)) return "LIST".*;
    if (std.mem.eql(u8, guid[4..], &fourcc_suffix)) return guid[0..4].*;
    return null;
}

pub const Chunk = struct {
    /// RIFF equivalent, or null for an unknown GUID.
    id: ?[4]u8,
    payload: u64,
    size: u64,
    /// Start of the following chunk, or the file end for an unpadded final chunk.
    next: u64,
};

/// Decodes one chunk header at `position` inside a file ending at `end`.
pub fn chunk(header: *const [CHUNK_HEADER_LEN]u8, position: u64, end: u64) error{MalformedChunk}!Chunk {
    const declared = std.mem.readInt(u64, header[16..24], .little);
    if (declared < CHUNK_HEADER_LEN) return error.MalformedChunk;
    const chunk_end = std.math.add(u64, position, declared) catch return error.MalformedChunk;
    if (chunk_end > end) return error.MalformedChunk;
    const aligned = std.math.add(u64, chunk_end, (8 - chunk_end % 8) % 8) catch return error.MalformedChunk;
    return .{
        .id = chunkId(header[0..16]),
        .payload = position + CHUNK_HEADER_LEN,
        .size = declared - CHUNK_HEADER_LEN,
        .next = @min(aligned, end),
    };
}

/// Re-wraps a little-endian RIFF/WAVE file's chunks as Wave64, for test
/// fixtures. The payloads are copied unchanged.
pub fn fromRiff(allocator: std.mem.Allocator, riff: []const u8) ![]u8 {
    if (riff.len < 12 or !std.mem.eql(u8, riff[0..4], "RIFF") or !std.mem.eql(u8, riff[8..12], "WAVE")) return error.NotRiff;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, &riff_guid);
    try out.appendNTimes(allocator, 0, 8);
    try out.appendSlice(allocator, &wave_guid);
    var pos: usize = 12;
    while (pos + 8 <= riff.len) {
        const size = std.mem.readInt(u32, riff[pos + 4 ..][0..4], .little);
        if (pos + 8 + size > riff.len) return error.NotRiff;
        const payload = riff[pos + 8 ..][0..size];
        while (out.items.len % 8 != 0) try out.append(allocator, 0);
        try out.appendSlice(allocator, if (std.mem.eql(u8, riff[pos..][0..4], "LIST")) &list_guid else &(riff[pos..][0..4].* ++ fourcc_suffix));
        var declared: [8]u8 = undefined;
        std.mem.writeInt(u64, &declared, CHUNK_HEADER_LEN + size, .little);
        try out.appendSlice(allocator, &declared);
        try out.appendSlice(allocator, payload);
        pos += 8 + size + (size & 1);
    }
    std.mem.writeInt(u64, out.items[16..24], out.items.len, .little);
    return out.toOwnedSlice(allocator);
}

test "Wave64 GUIDs map to RIFF chunk IDs" {
    try std.testing.expectEqualSlices(u8, "fmt ", &chunkId(&fourccGuid("fmt ")).?);
    try std.testing.expectEqualSlices(u8, "LIST", &chunkId(&list_guid).?);
    try std.testing.expect(chunkId(&riff_guid) == null);
    var header: [CHUNK_HEADER_LEN]u8 = undefined;
    header[0..16].* = fourccGuid("data");
    std.mem.writeInt(u64, header[16..24], CHUNK_HEADER_LEN + 5, .little);
    const data = try chunk(&header, 40, 200);
    try std.testing.expectEqual(@as(u64, 5), data.size);
    try std.testing.expectEqual(@as(u64, 72), data.next);
    try std.testing.expectEqual(@as(u64, 69), (try chunk(&header, 40, 69)).next);
    try std.testing.expectError(error.MalformedChunk, chunk(&header, 40, 68));
    std.mem.writeInt(u64, header[16..24], 3, .little);
    try std.testing.expectError(error.MalformedChunk, chunk(&header, 40, 200));
}
