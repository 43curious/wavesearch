//! Catalog waveforms: split from db.zig, sharing its connection, locks and helpers.
const std = @import("std");
const query_cancel = @import("query.zig");
const c = @import("c");
const db = @import("db.zig");

const WAVEFORM_CLAIM_LEASE_NS: i64 = 5 * std.time.ns_per_min;

pub const LegacyWaveformIdentity = struct {
    connection_serial: u64,
    file_id: i64,
    content_hash: i64,
    file_size: i64,
    mtime_ns: i64,
};

pub const WaveformWorkItem = struct {
    file_id: i32,
    path: []u8,
    content_hash: i64,
    file_size: i64,
    mtime_ns: i64,
    claim_token: u64,
    claim_until_ns: i64,

    pub fn deinit(self: *WaveformWorkItem, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub const WaveformCacheStatus = struct {
    universal_count: i64 = 0,
    detailed_count: i64 = 0,
    pending_count: i64 = 0,
    failed_count: i64 = 0,
    universal_bytes: i64 = 0,
    detailed_bytes: i64 = 0,
    detailed_budget_bytes: i64 = 0,
};

pub fn getWaveform(allocator: std.mem.Allocator, path: []const u8) !?[]f32 {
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

pub fn legacyWaveformIdentity(path: []const u8) !?LegacyWaveformIdentity {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT id,content_hash,file_size,mtime_ns FROM files WHERE path=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindText(stmt, 1, path);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    return .{
        .connection_serial = db.connection_serial,
        .file_id = c.sqlite3_column_int64(stmt, 0),
        .content_hash = c.sqlite3_column_int64(stmt, 1),
        .file_size = c.sqlite3_column_int64(stmt, 2),
        .mtime_ns = c.sqlite3_column_int64(stmt, 3),
    };
}

pub fn saveWaveformIfIdentity(path: []const u8, identity: LegacyWaveformIdentity, samples: []const f32) !bool {
    db.lock();
    defer db.mutex.unlock();
    if (identity.connection_serial != db.connection_serial) return false;
    const stmt = try db.prepareLocked("UPDATE files SET waveform=? WHERE path=? AND id=? AND content_hash=? AND file_size=? AND mtime_ns=?");
    defer _ = c.sqlite3_finalize(stmt);
    const bytes = std.mem.sliceAsBytes(samples);
    if (c.sqlite3_bind_blob(stmt, 1, bytes.ptr, @intCast(bytes.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
    try db.bindText(stmt, 2, path);
    try db.bindInt64(stmt, 3, identity.file_id);
    try db.bindInt64(stmt, 4, identity.content_hash);
    try db.bindInt64(stmt, 5, identity.file_size);
    try db.bindInt64(stmt, 6, identity.mtime_ns);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    return c.sqlite3_changes(try db.handleLocked()) == 1;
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

pub fn loadWaveformCacheBlob(path: []const u8, output: []u8) !?usize {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT a.blob FROM waveform_analyses a JOIN files f ON f.id=a.file_id WHERE f.path=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindText(stmt, 1, path);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    const blob = c.sqlite3_column_blob(stmt, 0) orelse return null;
    const byte_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
    if (byte_len == 0 or byte_len > output.len) return error.WaveformCacheBufferTooSmall;
    @memcpy(output[0..byte_len], @as([*]const u8, @ptrCast(blob))[0..byte_len]);
    return byte_len;
}

pub fn getWaveformCacheBlob(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) !?[]u8 {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT a.blob FROM waveform_analyses a JOIN files f ON f.id=a.file_id WHERE f.path=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindText(stmt, 1, path);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    const blob = c.sqlite3_column_blob(stmt, 0) orelse return null;
    const byte_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
    if (byte_len == 0 or byte_len > max_bytes) return error.InvalidWaveformCacheBlob;
    return @as(?[]u8, try allocator.dupe(u8, @as([*]const u8, @ptrCast(blob))[0..byte_len]));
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

pub fn refreshLegacyWaveformIdentity(file_id: i32, expected_hash: i64, file_size: i64, mtime_ns: i64) !bool {
    if (file_id <= 0 or file_size < 0 or mtime_ns < 0) return false;
    db.lock();
    defer db.mutex.unlock();
    const update = try db.prepareLocked("UPDATE files SET file_size=?,mtime_ns=? WHERE id=? AND content_hash=? AND (file_size<0 OR mtime_ns<0)");
    defer _ = c.sqlite3_finalize(update);
    try db.bindInt64(update, 1, file_size);
    try db.bindInt64(update, 2, mtime_ns);
    try db.bindInt(update, 3, file_id);
    try db.bindInt64(update, 4, expected_hash);
    if (c.sqlite3_step(update) != c.SQLITE_DONE) return error.StepFailed;
    const verify = try db.prepareLocked("SELECT COUNT(*) FROM files WHERE id=? AND content_hash=? AND file_size=? AND mtime_ns=?");
    defer _ = c.sqlite3_finalize(verify);
    try db.bindInt(verify, 1, file_id);
    try db.bindInt64(verify, 2, expected_hash);
    try db.bindInt64(verify, 3, file_size);
    try db.bindInt64(verify, 4, mtime_ns);
    if (c.sqlite3_step(verify) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(verify, 0) == 1;
}

pub fn waveformTierBlobSize(file_id: i32, detailed: bool, max_bytes: usize) !?usize {
    db.lock();
    defer db.mutex.unlock();
    const stmt = if (detailed)
        try db.cachedStmtLocked(.waveform_tier_size_detailed, "SELECT length(detailed_blob) FROM waveform_tiers WHERE file_id=? AND detailed_blob IS NOT NULL")
    else
        try db.cachedStmtLocked(.waveform_tier_size_universal, "SELECT length(universal_blob) FROM waveform_tiers WHERE file_id=?");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt(stmt, 1, file_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    const byte_len = c.sqlite3_column_int64(stmt, 0);
    if (byte_len <= 0 or byte_len > max_bytes) return error.InvalidWaveformCacheBlob;
    return @intCast(byte_len);
}

pub fn loadWaveformTierBlob(file_id: i32, detailed: bool, output: []u8) !?usize {
    db.lock();
    defer db.mutex.unlock();
    const stmt = if (detailed)
        try db.cachedStmtLocked(.waveform_tier_load_detailed, "SELECT detailed_blob FROM waveform_tiers WHERE file_id=? AND detailed_blob IS NOT NULL")
    else
        try db.cachedStmtLocked(.waveform_tier_load_universal, "SELECT universal_blob FROM waveform_tiers WHERE file_id=?");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt(stmt, 1, file_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    const blob = c.sqlite3_column_blob(stmt, 0) orelse return null;
    const byte_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
    if (byte_len == 0 or byte_len > output.len) return error.WaveformCacheBufferTooSmall;
    @memcpy(output[0..byte_len], @as([*]const u8, @ptrCast(blob))[0..byte_len]);
    return byte_len;
}

fn waveformDetailedBytesLocked() !i64 {
    const stmt = try db.prepareLocked("SELECT detailed_bytes FROM catalog_stats WHERE singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int64(stmt, 0);
}

fn waveformDetailedCountLocked() !i64 {
    const stmt = try db.prepareLocked("SELECT detailed_count FROM catalog_stats WHERE singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int64(stmt, 0);
}

fn waveformDetailedBudgetLocked() !i64 {
    const stmt = try db.prepareLocked("SELECT detailed_budget_bytes FROM waveform_cache_state WHERE singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int64(stmt, 0);
}

fn evictDetailedWaveformsLocked(protected_file_id: i32) !void {
    const budget = try waveformDetailedBudgetLocked();
    var bytes = try waveformDetailedBytesLocked();
    var count = try waveformDetailedCountLocked();
    if (bytes <= budget and count <= 10000) return;
    const oldest = try db.prepareLocked("SELECT file_id,detailed_bytes FROM waveform_tiers WHERE detailed_blob IS NOT NULL AND file_id!=? ORDER BY detailed_access_ns,file_id LIMIT 256");
    defer _ = c.sqlite3_finalize(oldest);
    try db.bindInt(oldest, 1, protected_file_id);
    const remove = try db.prepareLocked("UPDATE waveform_tiers SET detailed_blob=NULL,detailed_bytes=0,detailed_access_ns=0 WHERE file_id=? AND detailed_blob IS NOT NULL");
    defer _ = c.sqlite3_finalize(remove);
    while (bytes > budget or count > 10000) {
        try query_cancel.check();
        var ids: [256]i32 = undefined;
        var used: usize = 0;
        _ = c.sqlite3_reset(oldest);
        while (used < ids.len and (bytes > budget or count > 10000)) {
            const rc = c.sqlite3_step(oldest);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            ids[used] = c.sqlite3_column_int(oldest, 0);
            used += 1;
            bytes -= c.sqlite3_column_int64(oldest, 1);
            count -= 1;
        }
        _ = c.sqlite3_reset(oldest);
        if (used == 0) break;
        for (ids[0..used]) |id| {
            _ = c.sqlite3_reset(remove);
            try db.bindInt(remove, 1, id);
            if (c.sqlite3_step(remove) != c.SQLITE_DONE) return error.StepFailed;
        }
    }
    if ((bytes > budget or count > 10000) and protected_file_id > 0) {
        _ = c.sqlite3_reset(remove);
        try db.bindInt(remove, 1, protected_file_id);
        if (c.sqlite3_step(remove) != c.SQLITE_DONE) return error.StepFailed;
    }
}

pub fn storeWaveformTiers(
    file_id: i32,
    expected_hash: i64,
    expected_size: i64,
    expected_mtime_ns: i64,
    codec_version: i32,
    universal: []const u8,
    detailed: ?[]const u8,
) !void {
    if (universal.len == 0 or universal.len > 1024 * 1024) return error.InvalidWaveformCacheBlob;
    if (detailed) |blob| if (blob.len == 0 or blob.len > 4 * 1024 * 1024) return error.InvalidWaveformCacheBlob;
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};

    const identity = try db.prepareLocked("SELECT COUNT(*) FROM files WHERE id=? AND content_hash=? AND file_size=? AND mtime_ns=?");
    defer _ = c.sqlite3_finalize(identity);
    try db.bindInt(identity, 1, file_id);
    try db.bindInt64(identity, 2, expected_hash);
    try db.bindInt64(identity, 3, expected_size);
    try db.bindInt64(identity, 4, expected_mtime_ns);
    if (c.sqlite3_step(identity) != c.SQLITE_ROW) return error.StepFailed;
    if (c.sqlite3_column_int(identity, 0) != 1) return error.StaleWaveformIdentity;

    const now_ns = db.wallClockNs();
    const stmt = try db.prepareLocked("INSERT INTO waveform_tiers(file_id,source_content_hash,source_file_size,source_mtime_ns,codec_version,universal_blob,universal_bytes,detailed_blob,detailed_bytes,detailed_access_ns) VALUES(?,?,?,?,?,?,?,?,?,?) ON CONFLICT(file_id) DO UPDATE SET source_content_hash=excluded.source_content_hash,source_file_size=excluded.source_file_size,source_mtime_ns=excluded.source_mtime_ns,codec_version=excluded.codec_version,universal_blob=excluded.universal_blob,universal_bytes=excluded.universal_bytes,detailed_blob=CASE WHEN excluded.detailed_blob IS NOT NULL THEN excluded.detailed_blob WHEN waveform_tiers.codec_version=excluded.codec_version THEN waveform_tiers.detailed_blob ELSE NULL END,detailed_bytes=CASE WHEN excluded.detailed_blob IS NOT NULL THEN excluded.detailed_bytes WHEN waveform_tiers.codec_version=excluded.codec_version THEN waveform_tiers.detailed_bytes ELSE 0 END,detailed_access_ns=CASE WHEN excluded.detailed_blob IS NOT NULL THEN excluded.detailed_access_ns WHEN waveform_tiers.codec_version=excluded.codec_version THEN waveform_tiers.detailed_access_ns ELSE 0 END");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, file_id);
    try db.bindInt64(stmt, 2, expected_hash);
    try db.bindInt64(stmt, 3, expected_size);
    try db.bindInt64(stmt, 4, expected_mtime_ns);
    try db.bindInt(stmt, 5, codec_version);
    if (c.sqlite3_bind_blob(stmt, 6, universal.ptr, @intCast(universal.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
    try db.bindInt64(stmt, 7, @intCast(universal.len));
    if (detailed) |blob| {
        if (c.sqlite3_bind_blob(stmt, 8, blob.ptr, @intCast(blob.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
        try db.bindInt64(stmt, 9, @intCast(blob.len));
        try db.bindInt64(stmt, 10, now_ns);
    } else {
        if (c.sqlite3_bind_null(stmt, 8) != c.SQLITE_OK) return error.BindFailed;
        try db.bindInt64(stmt, 9, 0);
        try db.bindInt64(stmt, 10, 0);
    }
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    if (detailed != null) try evictDetailedWaveformsLocked(file_id);
    const clear_failure = try db.prepareLocked("DELETE FROM waveform_failures WHERE file_id=?");
    defer _ = c.sqlite3_finalize(clear_failure);
    try db.bindInt(clear_failure, 1, file_id);
    if (c.sqlite3_step(clear_failure) != c.SQLITE_DONE) return error.StepFailed;
    const clear_claim = try db.prepareLocked("UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=?");
    defer _ = c.sqlite3_finalize(clear_claim);
    try db.bindInt(clear_claim, 1, file_id);
    if (c.sqlite3_step(clear_claim) != c.SQLITE_DONE) return error.StepFailed;
    try db.execLocked("COMMIT;");
}

pub fn touchDetailedWaveform(file_id: i32) !void {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.cachedStmtLocked(.waveform_tier_touch_detailed, "UPDATE waveform_tiers SET detailed_access_ns=? WHERE file_id=? AND detailed_blob IS NOT NULL");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt64(stmt, 1, db.wallClockNs());
    try db.bindInt(stmt, 2, file_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
}

pub fn setWaveformDetailedBudget(bytes: i64) !void {
    if (bytes < 0 or bytes > 512 * 1024 * 1024) return error.InvalidWaveformCacheBudget;
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const stmt = try db.prepareLocked("UPDATE waveform_cache_state SET detailed_budget_bytes=? WHERE singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, bytes);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    try evictDetailedWaveformsLocked(-1);
    try db.execLocked("COMMIT;");
}

pub fn nextWaveformWork(allocator: std.mem.Allocator) !?WaveformWorkItem {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const now_ns = db.wallClockNs();
    const state = try db.prepareLocked("SELECT universal_scan_complete,waveform_claimed_file_id,waveform_claim_until_ns FROM waveform_cache_state WHERE singleton=1");
    defer _ = c.sqlite3_finalize(state);
    if (c.sqlite3_step(state) != c.SQLITE_ROW) return error.StepFailed;
    const claimed_file_id = c.sqlite3_column_int(state, 1);
    const claim_until_ns = c.sqlite3_column_int64(state, 2);
    if (claimed_file_id != 0 and claim_until_ns > now_ns) {
        try db.execLocked("COMMIT;");
        return null;
    }
    if (claimed_file_id != 0) {
        const reclaim = try db.prepareLocked("UPDATE waveform_cache_state SET universal_cursor_file_id=CASE WHEN ?>0 THEN ?-1 ELSE 0 END,universal_scan_complete=0,waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1");
        defer _ = c.sqlite3_finalize(reclaim);
        try db.bindInt(reclaim, 1, claimed_file_id);
        try db.bindInt(reclaim, 2, claimed_file_id);
        if (c.sqlite3_step(reclaim) != c.SQLITE_DONE) return error.StepFailed;
    }
    if (c.sqlite3_column_int(state, 0) != 0) {
        const retries = try db.prepareLocked("SELECT COUNT(*) FROM waveform_failures x JOIN files f ON f.id=x.file_id AND f.content_hash=x.source_content_hash AND f.file_size=x.source_file_size AND f.mtime_ns=x.source_mtime_ns WHERE x.permanent=0 AND x.retry_after_ns<=?");
        defer _ = c.sqlite3_finalize(retries);
        try db.bindInt64(retries, 1, now_ns);
        if (c.sqlite3_step(retries) != c.SQLITE_ROW) return error.StepFailed;
        if (c.sqlite3_column_int64(retries, 0) == 0) {
            try db.execLocked("COMMIT;");
            return null;
        }
        try db.execLocked("UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1;");
    }
    const stmt = try db.prepareLocked("SELECT f.id,f.path,f.content_hash,f.file_size,f.mtime_ns FROM files f LEFT JOIN waveform_tiers w ON w.file_id=f.id LEFT JOIN waveform_failures x ON x.file_id=f.id AND x.source_content_hash=f.content_hash AND x.source_file_size=f.file_size AND x.source_mtime_ns=f.mtime_ns WHERE f.id>(SELECT universal_cursor_file_id FROM waveform_cache_state WHERE singleton=1) AND w.file_id IS NULL AND (x.file_id IS NULL OR (x.permanent=0 AND x.retry_after_ns<=?)) ORDER BY f.id LIMIT 1");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, now_ns);
    var rc = c.sqlite3_step(stmt);
    if (rc != c.SQLITE_ROW) {
        if (rc != c.SQLITE_DONE) return error.StepFailed;
        try db.execLocked("UPDATE waveform_cache_state SET universal_cursor_file_id=0 WHERE singleton=1;");
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);
        try db.bindInt64(stmt, 1, now_ns);
        rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) {
            try db.execLocked("UPDATE waveform_cache_state SET universal_scan_complete=1,universal_cursor_file_id=(SELECT COALESCE(MAX(id),0) FROM files) WHERE singleton=1;");
            try db.execLocked("COMMIT;");
            return null;
        }
        if (rc != c.SQLITE_ROW) return error.StepFailed;
    }
    const file_id = c.sqlite3_column_int(stmt, 0);
    const path_ptr = c.sqlite3_column_text(stmt, 1) orelse return error.InvalidPath;
    const path_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
    const token_stmt = try db.prepareLocked("SELECT random()");
    defer _ = c.sqlite3_finalize(token_stmt);
    if (c.sqlite3_step(token_stmt) != c.SQLITE_ROW) return error.StepFailed;
    var claim_token: u64 = @bitCast(c.sqlite3_column_int64(token_stmt, 0));
    if (claim_token == 0) claim_token = 1;
    const claim_until = now_ns + WAVEFORM_CLAIM_LEASE_NS;
    const result = WaveformWorkItem{
        .file_id = file_id,
        .path = try allocator.dupe(u8, path_ptr[0..path_len]),
        .content_hash = c.sqlite3_column_int64(stmt, 2),
        .file_size = c.sqlite3_column_int64(stmt, 3),
        .mtime_ns = c.sqlite3_column_int64(stmt, 4),
        .claim_token = claim_token,
        .claim_until_ns = claim_until,
    };
    errdefer allocator.free(result.path);
    const advance = try db.prepareLocked("UPDATE waveform_cache_state SET universal_cursor_file_id=?,universal_scan_complete=0,waveform_claimed_file_id=?,waveform_claim_token=?,waveform_claim_until_ns=? WHERE singleton=1");
    defer _ = c.sqlite3_finalize(advance);
    try db.bindInt(advance, 1, file_id);
    try db.bindInt(advance, 2, file_id);
    try db.bindInt64(advance, 3, @bitCast(claim_token));
    try db.bindInt64(advance, 4, claim_until);
    if (c.sqlite3_step(advance) != c.SQLITE_DONE) return error.StepFailed;
    try db.execLocked("COMMIT;");
    return result;
}

pub fn renewWaveformWork(file_id: i32, claim_token: u64) !void {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("UPDATE waveform_cache_state SET waveform_claim_until_ns=? WHERE singleton=1 AND waveform_claimed_file_id=? AND waveform_claim_token=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, db.wallClockNs() + WAVEFORM_CLAIM_LEASE_NS);
    try db.bindInt(stmt, 2, file_id);
    try db.bindInt64(stmt, 3, @bitCast(claim_token));
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    if (c.sqlite3_changes(try db.handleLocked()) == 0) return error.StaleWaveformClaim;
}

pub fn releaseWaveformWork(file_id: i32, claim_token: u64) !void {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=? AND waveform_claim_token=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, file_id);
    try db.bindInt64(stmt, 2, @bitCast(claim_token));
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    if (c.sqlite3_changes(try db.handleLocked()) != 0) return;
    const state = try db.prepareLocked("SELECT waveform_claimed_file_id FROM waveform_cache_state WHERE singleton=1");
    defer _ = c.sqlite3_finalize(state);
    if (c.sqlite3_step(state) != c.SQLITE_ROW) return error.StepFailed;
    if (c.sqlite3_column_int(state, 0) != 0) return error.StaleWaveformClaim;
}

pub fn recordWaveformFailure(file_id: i32, expected_hash: i64, expected_size: i64, expected_mtime_ns: i64, claim_token: ?u64, permanent: bool, detail: []const u8) !void {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    if (claim_token) |token| {
        const claim = try db.prepareLocked("SELECT COUNT(*) FROM waveform_cache_state WHERE singleton=1 AND waveform_claimed_file_id=? AND waveform_claim_token=?");
        defer _ = c.sqlite3_finalize(claim);
        try db.bindInt(claim, 1, file_id);
        try db.bindInt64(claim, 2, @bitCast(token));
        if (c.sqlite3_step(claim) != c.SQLITE_ROW) return error.StepFailed;
        if (c.sqlite3_column_int(claim, 0) != 1) return error.StaleWaveformClaim;
    }
    const retry_after = if (permanent) @as(i64, 0) else db.wallClockNs() + 30 * std.time.ns_per_s;
    const stmt = try db.prepareLocked("INSERT INTO waveform_failures(file_id,source_content_hash,source_file_size,source_mtime_ns,permanent,attempt_count,retry_after_ns,detail) SELECT id,?,?,?,?,1,?,? FROM files WHERE id=? AND content_hash=? AND file_size=? AND mtime_ns=? AND NOT EXISTS(SELECT 1 FROM waveform_tiers WHERE file_id=?) ON CONFLICT(file_id) DO UPDATE SET source_file_size=excluded.source_file_size,source_mtime_ns=excluded.source_mtime_ns,permanent=excluded.permanent,attempt_count=waveform_failures.attempt_count+1,retry_after_ns=excluded.retry_after_ns,detail=excluded.detail WHERE waveform_failures.source_content_hash=excluded.source_content_hash AND waveform_failures.source_file_size=excluded.source_file_size AND waveform_failures.source_mtime_ns=excluded.source_mtime_ns");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, expected_hash);
    try db.bindInt64(stmt, 2, expected_size);
    try db.bindInt64(stmt, 3, expected_mtime_ns);
    try db.bindInt(stmt, 4, if (permanent) 1 else 0);
    try db.bindInt64(stmt, 5, retry_after);
    try db.bindText(stmt, 6, detail[0..@min(detail.len, 1024)]);
    try db.bindInt(stmt, 7, file_id);
    try db.bindInt64(stmt, 8, expected_hash);
    try db.bindInt64(stmt, 9, expected_size);
    try db.bindInt64(stmt, 10, expected_mtime_ns);
    try db.bindInt(stmt, 11, file_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    if (c.sqlite3_changes(try db.handleLocked()) == 0) {
        const completed = try db.prepareLocked("SELECT COUNT(*) FROM waveform_tiers w JOIN files f ON f.id=w.file_id WHERE w.file_id=? AND f.content_hash=? AND f.file_size=? AND f.mtime_ns=?");
        defer _ = c.sqlite3_finalize(completed);
        try db.bindInt(completed, 1, file_id);
        try db.bindInt64(completed, 2, expected_hash);
        try db.bindInt64(completed, 3, expected_size);
        try db.bindInt64(completed, 4, expected_mtime_ns);
        if (c.sqlite3_step(completed) != c.SQLITE_ROW) return error.StepFailed;
        if (c.sqlite3_column_int(completed, 0) == 0) return error.StaleWaveformIdentity;
    }
    const clear_claim_sql: [*:0]const u8 = if (claim_token != null)
        "UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=? AND waveform_claim_token=?"
    else
        "UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=?";
    const clear_claim = try db.prepareLocked(clear_claim_sql);
    defer _ = c.sqlite3_finalize(clear_claim);
    try db.bindInt(clear_claim, 1, file_id);
    if (claim_token) |token| try db.bindInt64(clear_claim, 2, @bitCast(token));
    if (c.sqlite3_step(clear_claim) != c.SQLITE_DONE) return error.StepFailed;
    try db.execLocked("COMMIT;");
}

pub fn waveformWorkPending() !bool {
    db.lock();
    defer db.mutex.unlock();
    return waveformWorkPendingLocked();
}

/// Caller holds `db.mutex`.
pub fn waveformWorkPendingLocked() !bool {
    const stmt = try db.cachedStmtLocked(.waveform_work_pending, "SELECT universal_scan_complete=0 OR EXISTS(SELECT 1 FROM waveform_failures x JOIN files f ON f.id=x.file_id AND f.content_hash=x.source_content_hash AND f.file_size=x.source_file_size AND f.mtime_ns=x.source_mtime_ns WHERE x.permanent=0 AND x.retry_after_ns<=?) FROM waveform_cache_state WHERE singleton=1");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt64(stmt, 1, db.wallClockNs());
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(stmt, 0) != 0;
}

/// Clear generated waveform data while preserving the catalog and search
/// refinements. Producers must be drained before callers discard their caches.
pub fn clearWaveformCache() !void {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    try db.execLocked("DELETE FROM waveform_tiers;");
    try db.execLocked("DELETE FROM waveform_analyses;");
    try db.execLocked("DELETE FROM waveform_failures;");
    try db.execLocked("UPDATE files SET waveform=NULL WHERE waveform IS NOT NULL;");
    try db.execLocked("UPDATE waveform_cache_state SET universal_cursor_file_id=0,universal_scan_complete=0,waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1;");
    try db.execLocked("COMMIT;");
}

pub fn waveformCacheStatus() !WaveformCacheStatus {
    db.lock();
    defer db.mutex.unlock();
    return waveformCacheStatusLocked();
}

/// Caller holds `db.mutex`.
pub fn waveformCacheStatusLocked() !WaveformCacheStatus {
    const stmt = try db.cachedStmtLocked(.waveform_cache_status, "SELECT s.universal_count,s.detailed_count,s.file_count-s.universal_count-s.waveform_failure_count,s.waveform_terminal_count,s.universal_bytes,s.detailed_bytes,w.detailed_budget_bytes FROM catalog_stats s JOIN waveform_cache_state w ON w.singleton=s.singleton WHERE s.singleton=1");
    defer db.releaseCachedStmt(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return .{
        .universal_count = c.sqlite3_column_int64(stmt, 0),
        .detailed_count = c.sqlite3_column_int64(stmt, 1),
        .pending_count = c.sqlite3_column_int64(stmt, 2),
        .failed_count = c.sqlite3_column_int64(stmt, 3),
        .universal_bytes = c.sqlite3_column_int64(stmt, 4),
        .detailed_bytes = c.sqlite3_column_int64(stmt, 5),
        .detailed_budget_bytes = c.sqlite3_column_int64(stmt, 6),
    };
}
