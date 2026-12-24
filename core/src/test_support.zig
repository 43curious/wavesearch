//! Fixtures and helpers shared by the tests_*.zig files.
const std = @import("std");
const db = @import("db.zig");
const main_c = @import("main_c.zig");
const c = db.c;

pub const allocator = std.testing.allocator;
pub const io = std.testing.io;

pub fn repeatedString(comptime text: []const u8, comptime count: usize) *const [text.len * count:0]u8 {
    const value = comptime blk: {
        var bytes: [text.len * count:0]u8 = undefined;
        for (0..count) |i| @memcpy(bytes[i * text.len ..][0..text.len], text);
        bytes[bytes.len] = 0;
        break :blk bytes;
    };
    return &value;
}

pub const Fixture = struct {
    tmp: std.testing.TmpDir,
    root: [:0]u8,
    db_path: []u8,

    pub fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{ .iterate = true });
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
        errdefer allocator.free(root);
        const db_path = try std.fmt.allocPrint(allocator, "{s}/index.sqlite", .{root});
        return .{ .tmp = tmp, .root = root, .db_path = db_path };
    }

    pub fn deinit(self: *Fixture) void {
        db.close();
        allocator.free(self.db_path);
        allocator.free(self.root);
        self.tmp.cleanup();
    }

    /// Native, like the paths that scans store. `sub` uses '/'.
    pub fn path(self: *Fixture, sub: []const u8) ![]u8 {
        const result = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ self.root, sub });
        std.mem.replaceScalar(u8, result[self.root.len..], '/', std.fs.path.sep);
        return result;
    }
};

pub fn writeWav(dir: std.Io.Dir, relative_path: []const u8, duration_ms: u32, seed: i16) !void {
    const sample_rate: u32 = 8000;
    const frames: u32 = @intCast((@as(u64, sample_rate) * duration_ms) / 1000);
    const data_size: u32 = frames * 2;
    const bytes = try allocator.alloc(u8, 44 + data_size);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 36 + data_size, .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], sample_rate, .little);
    std.mem.writeInt(u32, bytes[28..32], sample_rate * 2, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], data_size, .little);
    var offset: usize = 44;
    var value = seed;
    while (offset < bytes.len) : (offset += 2) {
        std.mem.writeInt(i16, bytes[offset..][0..2], value, .little);
        value +%= 97;
    }
    try dir.writeFile(io, .{ .sub_path = relative_path, .data = bytes });
}

pub fn writeFingerprintWav(dir: std.Io.Dir, relative_path: []const u8, rate: u32, start_seconds: f64, duration_seconds: f64, gain: f64, unrelated: bool) !void {
    const frames: u32 = @intFromFloat(@as(f64, @floatFromInt(rate)) * duration_seconds);
    const data_size = frames * 2;
    const bytes = try allocator.alloc(u8, 44 + data_size);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 36 + data_size, .little);
    @memcpy(bytes[8..12], "WAVE");
    @memcpy(bytes[12..16], "fmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], rate, .little);
    std.mem.writeInt(u32, bytes[28..32], rate * 2, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], data_size, .little);
    for (0..frames) |i| {
        const t = start_seconds + @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate));
        const value = if (unrelated)
            0.55 * @sin(2.0 * std.math.pi * (70.0 * t + 95.0 * t * t))
        else
            0.45 * @sin(2.0 * std.math.pi * (180.0 * t + 330.0 * t * t)) + (if (@mod(t, 0.2) < 0.008) 0.3 * @sin(2.0 * std.math.pi * 2100.0 * t) else 0);
        const sample: i16 = @intFromFloat(std.math.clamp(value * gain, -1.0, 1.0) * 30_000.0);
        std.mem.writeInt(i16, bytes[44 + i * 2 ..][0..2], sample, .little);
    }
    try dir.writeFile(io, .{ .sub_path = relative_path, .data = bytes });
}

pub fn writeFingerprintAiff(dir: std.Io.Dir, relative_path: []const u8, rate: u32, duration_seconds: f64, gain: f64) !void {
    const frames: u32 = @intFromFloat(@as(f64, @floatFromInt(rate)) * duration_seconds);
    const data_size: usize = frames * 2;
    const total = 12 + 8 + 18 + 8 + 8 + data_size;
    const bytes = try allocator.alloc(u8, total);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "FORM");
    std.mem.writeInt(u32, bytes[4..8], @intCast(total - 8), .big);
    @memcpy(bytes[8..12], "AIFF");
    @memcpy(bytes[12..16], "COMM");
    std.mem.writeInt(u32, bytes[16..20], 18, .big);
    std.mem.writeInt(u16, bytes[20..22], 1, .big);
    std.mem.writeInt(u32, bytes[22..26], frames, .big);
    std.mem.writeInt(u16, bytes[26..28], 16, .big);
    const rate80 = if (rate == 48_000) [_]u8{ 0x40, 0x0e, 0xbb, 0x80, 0, 0, 0, 0, 0, 0 } else [_]u8{ 0x40, 0x0e, 0xac, 0x44, 0, 0, 0, 0, 0, 0 };
    @memcpy(bytes[28..38], &rate80);
    @memcpy(bytes[38..42], "SSND");
    std.mem.writeInt(u32, bytes[42..46], @intCast(data_size + 8), .big);
    for (0..frames) |i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate));
        const value = 0.45 * @sin(2.0 * std.math.pi * (180.0 * t + 330.0 * t * t)) + (if (@mod(t, 0.2) < 0.008) 0.3 * @sin(2.0 * std.math.pi * 2100.0 * t) else 0);
        const sample: i16 = @intFromFloat(std.math.clamp(value * gain, -1.0, 1.0) * 30_000.0);
        std.mem.writeInt(i16, bytes[54 + i * 2 ..][0..2], sample, .big);
    }
    try dir.writeFile(io, .{ .sub_path = relative_path, .data = bytes });
}

/// Stores a one-sample overview for an indexed file.
pub fn storeWaveform(old: db.FileInfo) !void {
    const waveform = @import("waveform.zig");
    const config = waveform.types.WSWaveformAnalyzerConfig{
        .struct_size = @sizeOf(waveform.types.WSWaveformAnalyzerConfig),
        .version = 1,
        .purpose = waveform.PURPOSE_DETAILED,
        .flags = waveform.FLAG_LOUDNESS,
        .backend = waveform.BACKEND_PORTABLE,
        .reserved0 = 0,
        .sample_rate = 8000,
        .total_frames = 1,
        .channel_count = 1,
        .reserved1 = 0,
        .source_file_size = old.file_size,
        .source_mtime_ns = old.mtime_ns,
        .source_content_hash = old.content_hash,
        .reserved = .{ 0, 0 },
    };
    const analyzer = try waveform.Analyzer.create(allocator, config);
    defer analyzer.deinit();
    const sample = [_]f32{0.25};
    try analyzer.push(.{ .struct_size = @sizeOf(waveform.types.WSWaveformPCMBuffer), .version = 1, .layout = waveform.LAYOUT_INTERLEAVED, .channel_count = 1, .frame_count = 1, .interleaved = &sample, .planes = null, .reserved = .{ 0, 0 } });
    const result = try analyzer.finish();
    defer result.deinit();
    const blob = try allocator.alloc(u8, try waveform.serializedSize(result, waveform.TIER_UNIVERSAL));
    defer allocator.free(blob);
    _ = try waveform.serialize(result, waveform.TIER_UNIVERSAL, blob);
    try db.waveforms.storeWaveformTiers(@intCast(old.id), old.content_hash, old.file_size, old.mtime_ns, 3, blob, null);
}

pub fn resultName(result: *const main_c.WSResult) []const u8 {
    return result.name[0..(std.mem.indexOfScalar(u8, &result.name, 0) orelse result.name.len)];
}

pub fn openFixture(fixture: *Fixture) !void {
    try db.open(allocator, fixture.db_path);
}

pub fn rawScalar(path: []const u8, sql: [*:0]const u8) !i64 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    var handle: ?*c.sqlite3 = null;
    if (c.sqlite3_open(path_z.ptr, &handle) != c.SQLITE_OK) return error.RawOpenFailed;
    defer _ = c.sqlite3_close(handle);
    try db.registerVectorFunctions(handle.?);
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, sql, -1, &stmt, null) != c.SQLITE_OK) return error.RawPrepareFailed;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.RawStepFailed;
    return c.sqlite3_column_int64(stmt, 0);
}

/// The first column of the first row as owned text.
pub fn rawText(path: []const u8, sql: [*:0]const u8) ![]u8 {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    var handle: ?*c.sqlite3 = null;
    if (c.sqlite3_open(path_z.ptr, &handle) != c.SQLITE_OK) return error.RawOpenFailed;
    defer _ = c.sqlite3_close(handle);
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, sql, -1, &stmt, null) != c.SQLITE_OK) return error.RawPrepareFailed;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.RawStepFailed;
    const text = c.sqlite3_column_text(stmt, 0) orelse return allocator.alloc(u8, 0);
    return allocator.dupe(u8, std.mem.span(text));
}

pub fn rawExec(path: []const u8, sql: [*:0]const u8) !void {
    const path_z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(path_z);
    var handle: ?*c.sqlite3 = null;
    if (c.sqlite3_open(path_z.ptr, &handle) != c.SQLITE_OK) return error.RawOpenFailed;
    defer _ = c.sqlite3_close(handle);
    try db.registerVectorFunctions(handle.?);
    if (c.sqlite3_exec(handle, sql, null, null, null) != c.SQLITE_OK) return error.RawExecFailed;
}

/// Rows that ABI-1 hosts wrote. Nothing writes them now, but migrations,
/// rescans and clearing the cache still have to handle them.
pub const legacy_waveforms = struct {
    pub fn getWaveform(path: []const u8) !?[]f32 {
        db.lock();
        defer db.mutex.unlock();
        const stmt = try db.prepareLocked("SELECT waveform FROM files WHERE path=? AND waveform IS NOT NULL");
        defer _ = c.sqlite3_finalize(stmt);
        try db.bindText(stmt, 1, path);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
        const blob = c.sqlite3_column_blob(stmt, 0) orelse return null;
        const byte_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        if (byte_len == 0 or byte_len % @sizeOf(f32) != 0) return null;
        const result = try allocator.alloc(f32, byte_len / @sizeOf(f32));
        @memcpy(std.mem.sliceAsBytes(result), @as([*]const u8, @ptrCast(blob))[0..byte_len]);
        return result;
    }

    pub fn saveWaveform(path: []const u8, samples: []const f32) !void {
        db.lock();
        defer db.mutex.unlock();
        const stmt = try db.prepareLocked("UPDATE files SET waveform=? WHERE path=?");
        defer _ = c.sqlite3_finalize(stmt);
        const bytes = std.mem.sliceAsBytes(samples);
        if (c.sqlite3_bind_blob(stmt, 1, bytes.ptr, @intCast(bytes.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
        try db.bindText(stmt, 2, path);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    }

    pub fn waveformCacheBlobSize(path: []const u8, max_bytes: usize) !?usize {
        db.lock();
        defer db.mutex.unlock();
        const stmt = try db.prepareLocked("SELECT length(a.blob) FROM waveform_analyses a JOIN files f ON f.id=a.file_id WHERE f.path=?");
        defer _ = c.sqlite3_finalize(stmt);
        try db.bindText(stmt, 1, path);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
        const byte_len = c.sqlite3_column_int64(stmt, 0);
        if (byte_len <= 0 or byte_len > max_bytes) return error.InvalidWaveformCacheBlob;
        return @intCast(byte_len);
    }

    pub fn saveWaveformCacheBlob(path: []const u8, bytes: []const u8) !void {
        if (bytes.len == 0 or bytes.len > 64 * 1024 * 1024) return error.InvalidWaveformCacheBlob;
        db.lock();
        defer db.mutex.unlock();
        const stmt = try db.prepareLocked("INSERT INTO waveform_analyses(file_id,blob) SELECT id,? FROM files WHERE path=? ON CONFLICT(file_id) DO UPDATE SET blob=excluded.blob");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_bind_blob(stmt, 1, bytes.ptr, @intCast(bytes.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
        try db.bindText(stmt, 2, path);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    }
};
