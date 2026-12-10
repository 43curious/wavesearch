//! One bounded chunk walker over RIFF, RIFX, RF64 and Wave64 WAVE files,
//! shared by the PCM decoder (`clap_audio`) and the metadata reader
//! (`wav_metadata`). Callers map its errors to their own classification and
//! apply their own limits and cancellation between chunks.
const std = @import("std");
const wave64 = @import("wave64.zig");

pub const Error = error{
    /// Not a WAVE file; metadata readers skip it.
    NotWave,
    TruncatedHeader,
    MalformedHeader,
    TruncatedChunk,
    MalformedChunk,
};

/// File prefix `Walker.init` needs: the Wave64 header, or RIFF plus `ds64`.
pub const PREFIX_LEN = 12 + 8 + 28;

pub const Chunk = struct {
    /// RIFF chunk ID; null for a Wave64 GUID without one.
    id: ?[4]u8,
    payload: u64,
    size: u64,
    /// Start of the following chunk (after padding/alignment).
    next: u64,

    pub fn is(self: Chunk, id: *const [4]u8) bool {
        return if (self.id) |own| std.mem.eql(u8, &own, id) else false;
    }
};

pub const Walker = struct {
    endian: std.builtin.Endian,
    is_wave64: bool,
    is_rf64: bool,
    /// End of the container, at most the file length.
    end: u64,
    position: u64,
    rf64_data_size: ?u64 = null,

    /// `prefix` holds the file's first `@min(file_len, PREFIX_LEN)` bytes.
    pub fn init(prefix: []const u8, file_len: u64) Error!Walker {
        if (wave64.isHeader(prefix)) {
            const end = std.mem.readInt(u64, prefix[16..24], .little);
            if (end < wave64.HEADER_LEN) return error.MalformedHeader;
            if (end > file_len) return error.TruncatedHeader;
            return .{ .endian = .little, .is_wave64 = true, .is_rf64 = false, .end = end, .position = wave64.HEADER_LEN };
        }
        if (prefix.len < 12 or !std.mem.eql(u8, prefix[8..12], "WAVE")) return error.NotWave;
        const is_rf64 = std.mem.eql(u8, prefix[0..4], "RF64");
        const endian: std.builtin.Endian = if (is_rf64 or std.mem.eql(u8, prefix[0..4], "RIFF")) .little else if (std.mem.eql(u8, prefix[0..4], "RIFX")) .big else return error.NotWave;
        const riff_size = std.mem.readInt(u32, prefix[4..8], endian);
        var walker: Walker = .{ .endian = endian, .is_wave64 = false, .is_rf64 = is_rf64, .end = @as(u64, riff_size) + 8, .position = 12 };
        if (is_rf64) {
            if (prefix.len < PREFIX_LEN) return error.TruncatedHeader;
            if (!std.mem.eql(u8, prefix[12..16], "ds64")) return error.MalformedHeader;
            const ds64_size: u64 = std.mem.readInt(u32, prefix[16..20], .little);
            if (ds64_size < 28) return error.MalformedChunk;
            walker.rf64_data_size = std.mem.readInt(u64, prefix[28..36], .little);
            if (riff_size == std.math.maxInt(u32)) {
                walker.end = std.math.add(u64, std.mem.readInt(u64, prefix[20..28], .little), 8) catch return error.MalformedHeader;
            }
            walker.position = std.math.add(u64, 20, ds64_size + (ds64_size & 1)) catch return error.MalformedChunk;
        }
        if (walker.end < walker.position) return error.MalformedHeader;
        if (walker.end > file_len) return error.TruncatedHeader;
        return walker;
    }

    pub fn done(self: Walker) bool {
        return self.position >= self.end;
    }

    /// Reads and validates the next chunk header through
    /// `source.readExact(offset, buffer)`; null at the container end.
    pub fn next(self: *Walker, source: anytype) !?Chunk {
        if (self.done()) return null;
        const header_len: usize = if (self.is_wave64) wave64.CHUNK_HEADER_LEN else 8;
        if (self.end - self.position < header_len) return error.MalformedChunk;
        var header: [wave64.CHUNK_HEADER_LEN]u8 = undefined;
        try source.readExact(self.position, header[0..header_len]);
        const chunk = if (self.is_wave64)
            wave64.chunk(&header, self.position, self.end) catch return error.TruncatedChunk
        else
            try self.riffChunk(header[0..8]);
        self.position = chunk.next;
        return .{ .id = chunk.id, .payload = chunk.payload, .size = chunk.size, .next = chunk.next };
    }

    fn riffChunk(self: Walker, header: *const [8]u8) Error!wave64.Chunk {
        const raw_size = std.mem.readInt(u32, header[4..8], self.endian);
        const size: u64 = if (self.is_rf64 and raw_size == std.math.maxInt(u32) and std.mem.eql(u8, header[0..4], "data"))
            self.rf64_data_size orelse return error.MalformedChunk
        else
            raw_size;
        const payload = self.position + 8;
        const end = std.math.add(u64, payload, size) catch return error.MalformedChunk;
        const next_position = std.math.add(u64, end, size & 1) catch return error.MalformedChunk;
        if (next_position > self.end) return error.TruncatedChunk;
        return .{ .id = header[0..4].*, .payload = payload, .size = size, .next = next_position };
    }
};

/// The `fmt ` and `data` chunks a walk found, for decoders that read the
/// header after a metadata pass. `duplicate` marks a second of either.
pub const AudioChunks = struct {
    endian: std.builtin.Endian = .little,
    format: ?Chunk = null,
    data: ?Chunk = null,
    duplicate: bool = false,
    /// The walk reached the container end without errors or limits.
    complete: bool = false,

    pub fn note(self: *AudioChunks, chunk: Chunk) void {
        const slot = if (chunk.is("fmt ")) &self.format else if (chunk.is("data")) &self.data else return;
        if (slot.* != null) self.duplicate = true;
        slot.* = chunk;
    }
};

const BytesSource = struct {
    bytes: []const u8,
    pub fn readExact(self: BytesSource, offset: u64, dest: []u8) !void {
        if (offset + dest.len > self.bytes.len) return error.TruncatedChunk;
        @memcpy(dest, self.bytes[@intCast(offset)..][0..dest.len]);
    }
};

test "RIFF, RF64 and Wave64 walks yield the same chunks" {
    const allocator = std.testing.allocator;
    const riff = "RIFF" ++ [_]u8{ 26, 0, 0, 0 } ++ "WAVE" ++ "fmt " ++ [_]u8{ 1, 0, 0, 0 } ++ "x\x00" ++ "data" ++ [_]u8{ 4, 0, 0, 0 } ++ "abcd";
    const w64 = try wave64.fromRiff(allocator, riff);
    defer allocator.free(w64);
    var rf64: [riff.len + 36]u8 = undefined;
    @memcpy(rf64[0..12], "RF64\xff\xff\xff\xffWAVE");
    @memcpy(rf64[12..20], "ds64" ++ [_]u8{ 28, 0, 0, 0 });
    std.mem.writeInt(u64, rf64[20..28], rf64.len - 8, .little);
    std.mem.writeInt(u64, rf64[28..36], 4, .little);
    @memset(rf64[36..48], 0);
    @memcpy(rf64[48..], riff[12..]);
    std.mem.writeInt(u32, rf64[rf64.len - 8 ..][0..4], std.math.maxInt(u32), .little);

    for ([_][]const u8{ riff, &rf64, w64 }) |file| {
        var walker = try Walker.init(file[0..@min(file.len, PREFIX_LEN)], file.len);
        var found: AudioChunks = .{};
        while (try walker.next(BytesSource{ .bytes = file })) |chunk| found.note(chunk);
        try std.testing.expect(walker.done() and !found.duplicate);
        try std.testing.expectEqual(@as(u64, 1), found.format.?.size);
        try std.testing.expectEqualStrings("abcd", file[@intCast(found.data.?.payload)..][0..@intCast(found.data.?.size)]);
    }
    try std.testing.expectError(error.NotWave, Walker.init("RIFF\x04\x00\x00\x00AIFF", 12));
    try std.testing.expectError(error.TruncatedHeader, Walker.init(riff[0..12], 12));
}
