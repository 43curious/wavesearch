//! Catalog embeddings: split from db.zig, sharing its connection, locks and helpers.
const std = @import("std");
const builtin = @import("builtin");
const vector = @import("vector.zig");
const sync = @import("sync.zig");
const query_cancel = @import("query.zig");
const optimization_schema = @import("schema_optimizations.zig");
const refinement_schema = @import("refinement_schema.zig");
const semantic_blocks = @import("semantic_blocks.zig");
const c = @import("c");
const storage_schema = @import("storage_schema.zig");
const move_schema = @import("move_schema.zig");
const selects = @import("selects.zig");
const category_schema = @import("category_schema.zig");
const metadata_schema = @import("metadata_schema.zig");
const Candidate = @import("types.zig").SearchCandidate;
const db = @import("db.zig");

// One reusable reader is enough for the latest-request worker and keeps the
// ceiling explicit: semantic scans are serialized, never multiplied by callers.
var semantic_reader_mutex: sync.Mutex = .{};
var semantic_reader: ?*c.sqlite3 = null;
var semantic_reader_serial: u64 = 0;
// Packed-scan candidates, reused across queries under semantic_reader_mutex so
// a corpus-sized array is not reallocated (and retained by malloc) per query.
var packed_candidates: std.ArrayList(PackedCandidate) = .empty;
pub const SemanticInfo = struct {
    connection_serial: u64,
    model_id: i64,
    dimension: usize,
    generation: i64,
};

pub const SemanticStatus = struct {
    active: bool = false,
    model_id: i64 = 0,
    dimension: i32 = 0,
    generation: i64 = 0,
    embedded_count: i64 = 0,
    pending_count: i64 = 0,
    failed_count: i64 = 0,
    model_key: [db.MODEL_KEY_CAPACITY]u8 = @splat(0),
};

pub const PendingSemanticFile = struct {
    id: i32,
    path: []u8,
    source_content_hash: i64,

    pub fn deinit(self: *PendingSemanticFile, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

pub fn freePendingSemanticFiles(allocator: std.mem.Allocator, files: []PendingSemanticFile) void {
    for (files) |*file| file.deinit(allocator);
    allocator.free(files);
}

pub const VectorSnapshot = struct {
    connection_serial: u64,
    model_id: i64,
    dimension: usize,
    generation: i64,
    file_ids: []i32,
    folder_ids: []i32,
    durations_ms: []i32,
    vectors: []f32,

    pub fn deinit(self: *VectorSnapshot, allocator: std.mem.Allocator) void {
        allocator.free(self.file_ids);
        allocator.free(self.folder_ids);
        allocator.free(self.durations_ms);
        allocator.free(self.vectors);
        self.* = undefined;
    }
};

pub fn closeSemanticReader() void {
    semantic_reader_mutex.lock();
    defer semantic_reader_mutex.unlock();
    if (semantic_reader) |reader| _ = c.sqlite3_close_v2(reader);
    semantic_reader = null;
    semantic_reader_serial = 0;
    packed_candidates.clearAndFree(std.heap.c_allocator);
}

fn registerSemanticModelLocked(model_key: []const u8, dimension: usize) !i64 {
    if (model_key.len == 0 or model_key.len >= db.MODEL_KEY_CAPACITY) return error.InvalidModelKey;
    if (dimension == 0 or dimension > vector.MAX_DIMENSION) return error.InvalidDimension;
    const insert = try db.prepareLocked("INSERT OR IGNORE INTO embedding_models(model_key,dimension,vector_format) VALUES(?,?,?)");
    defer _ = c.sqlite3_finalize(insert);
    try db.bindText(insert, 1, model_key);
    try db.bindInt(insert, 2, @intCast(dimension));
    try db.bindText(insert, 3, vector.VECTOR_FORMAT);
    if (c.sqlite3_step(insert) != c.SQLITE_DONE) return error.InsertFailed;

    const lookup = try db.prepareLocked("SELECT id,dimension,vector_format FROM embedding_models WHERE model_key=?");
    defer _ = c.sqlite3_finalize(lookup);
    try db.bindText(lookup, 1, model_key);
    if (c.sqlite3_step(lookup) != c.SQLITE_ROW) return error.ModelNotFound;
    if (c.sqlite3_column_int(lookup, 1) != dimension) return error.ModelIdentityConflict;
    const format_ptr = c.sqlite3_column_text(lookup, 2) orelse return error.ModelIdentityConflict;
    const format = format_ptr[0..@intCast(c.sqlite3_column_bytes(lookup, 2))];
    if (!std.mem.eql(u8, format, vector.VECTOR_FORMAT)) return error.ModelIdentityConflict;
    return c.sqlite3_column_int64(lookup, 0);
}

pub fn registerSemanticModel(model_key: []const u8, dimension: usize) !i64 {
    db.lock();
    defer db.mutex.unlock();
    return registerSemanticModelLocked(model_key, dimension);
}

pub fn activateSemanticModel(model_id: i64) !void {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("UPDATE semantic_state SET generation=generation+(active_model_id IS NOT ?),active_model_id=? WHERE singleton=1 AND EXISTS(SELECT 1 FROM embedding_models WHERE id=?)");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt64(stmt, 2, model_id);
    try db.bindInt64(stmt, 3, model_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.UpdateFailed;
    if (c.sqlite3_changes(try db.handleLocked()) != 1) return error.ModelNotFound;
}

pub fn setSemanticModel(model_key: []const u8, dimension: usize) !i64 {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const model_id = try registerSemanticModelLocked(model_key, dimension);
    const stmt = try db.prepareLocked("UPDATE semantic_state SET generation=generation+(active_model_id IS NOT ?),active_model_id=? WHERE singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt64(stmt, 2, model_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.UpdateFailed;
    try db.execLocked("COMMIT;");
    return model_id;
}

pub fn upsertSemanticEmbedding(allocator: std.mem.Allocator, file_id: i32, source_content_hash: i64, values: []const f32) !void {
    db.lock();
    defer db.mutex.unlock();
    const info = (try activeSemanticInfoLocked()) orelse return error.NoActiveSemanticModel;
    return upsertSemanticEmbeddingLocked(allocator, info.model_id, info.dimension, file_id, source_content_hash, values);
}

pub fn upsertSemanticEmbeddingForModel(allocator: std.mem.Allocator, model_id: i64, file_id: i32, source_content_hash: i64, values: []const f32) !void {
    db.lock();
    defer db.mutex.unlock();
    const model = try db.prepareLocked("SELECT dimension FROM embedding_models WHERE id=?");
    defer _ = c.sqlite3_finalize(model);
    try db.bindInt64(model, 1, model_id);
    if (c.sqlite3_step(model) != c.SQLITE_ROW) return error.ModelNotFound;
    const dimension = c.sqlite3_column_int64(model, 0);
    if (dimension <= 0 or dimension > vector.MAX_DIMENSION) return error.InvalidStoredDimension;
    return upsertSemanticEmbeddingLocked(allocator, model_id, @intCast(dimension), file_id, source_content_hash, values);
}

fn upsertSemanticEmbeddingLocked(allocator: std.mem.Allocator, model_id: i64, dimension: usize, file_id: i32, source_content_hash: i64, values: []const f32) !void {
    if (values.len != dimension) return error.DimensionMismatch;
    const bytes = try vector.serializeNormalized(allocator, values);
    defer allocator.free(bytes);

    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const file = try db.prepareLocked("SELECT content_hash FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(file);
    try db.bindInt(file, 1, file_id);
    if (c.sqlite3_step(file) != c.SQLITE_ROW) return error.FileNotFound;
    if (c.sqlite3_column_int64(file, 0) != source_content_hash) return error.StaleContentHash;

    const stmt = try db.prepareLocked("INSERT INTO file_embeddings(model_id,file_id,source_content_hash,vector) VALUES(?,?,?,?) " ++
        "ON CONFLICT(model_id,file_id) DO UPDATE SET source_content_hash=excluded.source_content_hash,vector=excluded.vector");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt(stmt, 2, file_id);
    try db.bindInt64(stmt, 3, source_content_hash);
    if (c.sqlite3_bind_blob(stmt, 4, bytes.ptr, @intCast(bytes.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.InsertFailed;
    const clear = try db.prepareLocked("DELETE FROM embedding_failures WHERE model_id=? AND file_id=? AND source_content_hash=?");
    defer _ = c.sqlite3_finalize(clear);
    try db.bindInt64(clear, 1, model_id);
    try db.bindInt(clear, 2, file_id);
    try db.bindInt64(clear, 3, source_content_hash);
    if (c.sqlite3_step(clear) != c.SQLITE_DONE) return error.DeleteFailed;
    try db.execLocked("COMMIT;");
}

/// Which pending files a refinement query returns. With host decoding, the
/// core decodes WAV/AIFF/AIFC itself and the host decodes every other format.
pub const PendingFormats = enum { all, built_in, host_decoded };

fn pendingSql(comptime table: []const u8, comptime owner: []const u8, comptime folder: bool, comptime formats: PendingFormats) [:0]const u8 {
    const index_clause = switch (formats) {
        .all => if (folder) "INDEXED BY idx_" ++ table ++ "_folder " else "",
        .built_in, .host_decoded => if (folder)
            "INDEXED BY idx_" ++ table ++ "_folder_decoder "
        else
            "INDEXED BY idx_" ++ table ++ "_decoder ",
    };
    return "SELECT f.id,f.path,f.content_hash FROM " ++ table ++ " p " ++
        index_clause ++
        "CROSS JOIN files f ON f.id=p.file_id WHERE p." ++ owner ++ "=? " ++
        (if (folder) "AND p.folder_id=? " else "") ++
        switch (formats) {
            .all => "",
            .built_in => "AND p.core_decoded=1 ",
            .host_decoded => "AND p.core_decoded=0 ",
        } ++ "AND p.file_id>? ORDER BY p.file_id LIMIT ?";
}

pub fn preparePendingLocked(comptime table: []const u8, comptime owner: []const u8, folder: bool, formats: PendingFormats) !*c.sqlite3_stmt {
    return switch (formats) {
        inline else => |comptime_formats| if (folder)
            db.prepareLocked(pendingSql(table, owner, true, comptime_formats))
        else
            db.prepareLocked(pendingSql(table, owner, false, comptime_formats)),
    };
}

pub fn pendingSemanticFiles(allocator: std.mem.Allocator, folder_id: ?i32, limit: usize) ![]PendingSemanticFile {
    return pendingSemanticFilesAfter(allocator, folder_id, limit, 0);
}

pub fn pendingSemanticFilesForModel(allocator: std.mem.Allocator, model_id: i64, folder_id: ?i32, limit: usize) ![]PendingSemanticFile {
    return pendingSemanticFilesForModelAfter(allocator, model_id, folder_id, limit, 0, .all);
}

pub fn pendingSemanticFilesForModelAfter(allocator: std.mem.Allocator, model_id: i64, folder_id: ?i32, limit: usize, after_id: i32, formats: PendingFormats) ![]PendingSemanticFile {
    db.lock();
    defer db.mutex.unlock();
    return pendingSemanticFilesLocked(allocator, model_id, folder_id, limit, after_id, formats);
}

fn pendingSemanticFilesAfter(allocator: std.mem.Allocator, folder_id: ?i32, limit: usize, after_id: i32) ![]PendingSemanticFile {
    db.lock();
    defer db.mutex.unlock();
    const info = (try activeSemanticInfoLocked()) orelse return error.NoActiveSemanticModel;
    return pendingSemanticFilesLocked(allocator, info.model_id, folder_id, limit, after_id, .all);
}

fn pendingSemanticFilesLocked(allocator: std.mem.Allocator, model_id: i64, folder_id: ?i32, limit: usize, after_id: i32, formats: PendingFormats) ![]PendingSemanticFile {
    if (limit == 0) return allocator.alloc(PendingSemanticFile, 0);
    // Drive retrieval from the pending index, including folder-scoped calls.
    // Completed catalog rows are never revisited by the next bounded batch.
    const stmt = try preparePendingLocked("pending_embeddings", "model_id", folder_id != null, formats);
    defer _ = c.sqlite3_finalize(stmt);
    defer if (builtin.is_test) {
        db.pending_query_steps[0] += @intCast(c.sqlite3_stmt_status(stmt, c.SQLITE_STMTSTATUS_VM_STEP, 0));
    };
    var index: c_int = 1;
    try db.bindInt64(stmt, index, model_id);
    index += 1;
    if (folder_id) |folder| {
        try db.bindInt(stmt, index, folder);
        index += 1;
    }
    try db.bindInt(stmt, index, after_id);
    index += 1;
    try db.bindInt(stmt, index, @intCast(@min(limit, @as(usize, std.math.maxInt(i32)))));

    var files: std.ArrayList(PendingSemanticFile) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const raw_id = c.sqlite3_column_int64(stmt, 0);
        if (raw_id <= 0 or raw_id > std.math.maxInt(i32)) return error.ResultIdOverflow;
        const path_ptr = c.sqlite3_column_text(stmt, 1) orelse return error.InvalidStoredPath;
        const path_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
        try files.append(allocator, .{
            .id = @intCast(raw_id),
            .path = try allocator.dupe(u8, path_ptr[0..path_len]),
            .source_content_hash = c.sqlite3_column_int64(stmt, 2),
        });
    }
    return files.toOwnedSlice(allocator);
}

pub fn recordEmbeddingFailure(file_id: i32, source_content_hash: i64, error_code: []const u8, detail: []const u8) !void {
    db.lock();
    defer db.mutex.unlock();
    const info = (try activeSemanticInfoLocked()) orelse return error.NoActiveSemanticModel;
    return recordEmbeddingFailureLocked(info.model_id, file_id, source_content_hash, error_code, detail);
}

pub fn recordEmbeddingFailureForModel(model_id: i64, file_id: i32, source_content_hash: i64, error_code: []const u8, detail: []const u8) !void {
    db.lock();
    defer db.mutex.unlock();
    return recordEmbeddingFailureLocked(model_id, file_id, source_content_hash, error_code, detail);
}

fn recordEmbeddingFailureLocked(model_id: i64, file_id: i32, source_content_hash: i64, error_code: []const u8, detail: []const u8) !void {
    if (error_code.len == 0 or error_code.len > 128 or detail.len > 4096) return error.InvalidFailureDetail;
    const file = try db.prepareLocked("SELECT content_hash FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(file);
    try db.bindInt(file, 1, file_id);
    if (c.sqlite3_step(file) != c.SQLITE_ROW) return error.FileNotFound;
    if (c.sqlite3_column_int64(file, 0) != source_content_hash) return error.StaleContentHash;
    const stmt = try db.prepareLocked("INSERT INTO embedding_failures(model_id,file_id,source_content_hash,error_code,detail) SELECT ?1,?2,?3,?4,?5 WHERE EXISTS(SELECT 1 FROM files WHERE id=?2 AND content_hash=?3) AND NOT EXISTS(SELECT 1 FROM file_embeddings WHERE model_id=?1 AND file_id=?2 AND source_content_hash=?3) " ++
        "ON CONFLICT(model_id,file_id) DO UPDATE SET source_content_hash=excluded.source_content_hash,error_code=excluded.error_code,detail=excluded.detail");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt(stmt, 2, file_id);
    try db.bindInt64(stmt, 3, source_content_hash);
    try db.bindText(stmt, 4, error_code);
    try db.bindText(stmt, 5, detail);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.InsertFailed;
}

fn activeSemanticInfoLocked() !?SemanticInfo {
    const stmt = try db.prepareLocked("SELECT m.id,m.dimension,s.generation FROM semantic_state s JOIN embedding_models m ON m.id=s.active_model_id WHERE s.singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    const dimension = c.sqlite3_column_int64(stmt, 1);
    if (dimension <= 0 or dimension > vector.MAX_DIMENSION) return error.InvalidStoredDimension;
    return .{
        .connection_serial = db.connection_serial,
        .model_id = c.sqlite3_column_int64(stmt, 0),
        .dimension = @intCast(dimension),
        .generation = c.sqlite3_column_int64(stmt, 2),
    };
}

pub fn activeSemanticInfo() !?SemanticInfo {
    db.lock();
    defer db.mutex.unlock();
    return activeSemanticInfoLocked();
}

/// Read-only capability check on the WAL lexical reader so keystroke checks
/// (`ws_search_needs_refinement`) do not contend with background writes on `db.mutex`.
pub fn hasActiveEmbeddingsForModel(model_key: []const u8) bool {
    const reader = db.LexicalReader.acquire() catch return false;
    defer reader.release();
    const stmt = db.prepareOn(reader.handle, "SELECT m.embedded_count,m.model_key FROM semantic_state s JOIN embedding_models m ON m.id=s.active_model_id WHERE s.singleton=1") catch return false;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return false;
    if (c.sqlite3_column_int64(stmt, 0) <= 0) return false;
    const ptr = c.sqlite3_column_text(stmt, 1) orelse return false;
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
    return std.mem.eql(u8, ptr[0..len], model_key);
}

pub fn semanticStatus() !SemanticStatus {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT s.generation,m.id,m.model_key,m.dimension,m.embedded_count,c.file_count,m.failed_count FROM semantic_state s JOIN catalog_stats c ON c.singleton=s.singleton LEFT JOIN embedding_models m ON m.id=s.active_model_id WHERE s.singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    var status = SemanticStatus{ .generation = c.sqlite3_column_int64(stmt, 0) };
    const total = c.sqlite3_column_int64(stmt, 5);
    if (c.sqlite3_column_type(stmt, 1) != c.SQLITE_NULL) {
        status.active = true;
        status.model_id = c.sqlite3_column_int64(stmt, 1);
        status.dimension = c.sqlite3_column_int(stmt, 3);
        status.embedded_count = c.sqlite3_column_int64(stmt, 4);
        status.failed_count = c.sqlite3_column_int64(stmt, 6);
        const key = c.sqlite3_column_text(stmt, 2) orelse return error.InvalidStoredModel;
        const len = @min(@as(usize, @intCast(c.sqlite3_column_bytes(stmt, 2))), status.model_key.len - 1);
        @memcpy(status.model_key[0..len], key[0..len]);
    }
    status.pending_count = total - status.embedded_count - status.failed_count;
    return status;
}

pub fn loadActiveVectorSnapshot(allocator: std.mem.Allocator) !?VectorSnapshot {
    db.lock();
    defer db.mutex.unlock();
    const info = (try activeSemanticInfoLocked()) orelse return null;

    const count_stmt = try db.prepareLocked("SELECT COUNT(*) FROM file_embeddings e JOIN files f ON f.id=e.file_id WHERE e.model_id=? AND e.source_content_hash=f.content_hash");
    defer _ = c.sqlite3_finalize(count_stmt);
    try db.bindInt64(count_stmt, 1, info.model_id);
    if (c.sqlite3_step(count_stmt) != c.SQLITE_ROW) return error.StepFailed;
    const count_raw = c.sqlite3_column_int64(count_stmt, 0);
    if (count_raw < 0) return error.InvalidStoredVector;
    const count: usize = @intCast(count_raw);

    var snapshot = VectorSnapshot{
        .connection_serial = info.connection_serial,
        .model_id = info.model_id,
        .dimension = info.dimension,
        .generation = info.generation,
        .file_ids = try allocator.alloc(i32, count),
        .folder_ids = undefined,
        .durations_ms = undefined,
        .vectors = undefined,
    };
    errdefer allocator.free(snapshot.file_ids);
    snapshot.folder_ids = try allocator.alloc(i32, count);
    errdefer allocator.free(snapshot.folder_ids);
    snapshot.durations_ms = try allocator.alloc(i32, count);
    errdefer allocator.free(snapshot.durations_ms);
    snapshot.vectors = try allocator.alloc(f32, std.math.mul(usize, count, info.dimension) catch return error.InvalidStoredVector);
    errdefer allocator.free(snapshot.vectors);

    const stmt = try db.prepareLocked("SELECT f.id,f.folder_id,f.duration_ms,e.vector FROM file_embeddings e JOIN files f ON f.id=e.file_id WHERE e.model_id=? AND e.source_content_hash=f.content_hash ORDER BY f.id");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, info.model_id);
    var row: usize = 0;
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW or row >= count) return error.StepFailed;
        const raw_id = c.sqlite3_column_int64(stmt, 0);
        if (raw_id < 0 or raw_id > std.math.maxInt(i32)) return error.ResultIdOverflow;
        snapshot.file_ids[row] = @intCast(raw_id);
        snapshot.folder_ids[row] = c.sqlite3_column_int(stmt, 1);
        snapshot.durations_ms[row] = c.sqlite3_column_int(stmt, 2);
        const blob = c.sqlite3_column_blob(stmt, 3) orelse return error.InvalidStoredVector;
        const byte_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 3));
        try vector.decodeNormalizedInto(@as([*]const u8, @ptrCast(blob))[0..byte_len], snapshot.vectors[row * info.dimension ..][0..info.dimension]);
        row += 1;
    }
    if (row != count) return error.StepFailed;
    return snapshot;
}

pub const StreamingVectorMatches = struct {
    model_id: i64,
    connection_serial: u64,
    generation: i64,
    matches: []vector.Match,
    quantized: bool = false,
    /// The unfiltered SQ8 scan read packed blocks (dirty ranges row by row).
    packed_blocks: bool = false,
    scanned: usize = 0,
    reranked: usize = 0,
    refinement_scanned: usize = 0,
};

pub const VectorRetrievalMode = enum { auto, exact, quantized };
pub const SQ8_MIN_ROWS: usize = 4096;
pub const SQ8_MAX_SEED: usize = 4096;

fn rollbackSemanticReader(reader: *c.sqlite3) void {
    // A sticky request cancellation must not interrupt cleanup and poison the
    // reusable reader's transaction state.
    c.sqlite3_progress_handler(reader, 0, null, null);
    _ = c.sqlite3_exec(reader, "ROLLBACK;", null, null, null);
    c.sqlite3_progress_handler(reader, 1000, db.queryProgress, null);
}

fn semanticReaderLocked(path: [:0]const u8, serial: u64) !*c.sqlite3 {
    if (semantic_reader) |reader| {
        if (semantic_reader_serial == serial) return reader;
        _ = c.sqlite3_close_v2(reader);
        semantic_reader = null;
        semantic_reader_serial = 0;
    }

    var opened: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path.ptr, &opened, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
        if (opened) |handle| _ = c.sqlite3_close_v2(handle);
        return error.DbOpenFailed;
    }
    const reader = opened orelse return error.DbOpenFailed;
    errdefer {
        _ = c.sqlite3_close_v2(reader);
        semantic_reader = null;
        semantic_reader_serial = 0;
    }
    try db.registerVectorFunctions(reader);
    c.sqlite3_progress_handler(reader, 1000, db.queryProgress, null);
    if (c.sqlite3_busy_timeout(reader, 5000) != c.SQLITE_OK) return error.PragmaFailed;
    if (c.sqlite3_exec(reader, "PRAGMA query_only=ON; PRAGMA cache_size=-16384;", null, null, null) != c.SQLITE_OK) return error.PragmaFailed;
    semantic_reader = reader;
    semantic_reader_serial = serial;
    return reader;
}

pub fn streamActiveVectorTopK(allocator: std.mem.Allocator, query: []const f32, filter: vector.Filter, k: usize) !?StreamingVectorMatches {
    return streamActiveVectorTopKWithMode(allocator, query, filter, k, .auto);
}

/// Exact remains available as the recall oracle and for selective SQL filters.
pub fn streamActiveVectorTopKWithMode(allocator: std.mem.Allocator, query: []const f32, filter: vector.Filter, k: usize, mode: VectorRetrievalMode) !?StreamingVectorMatches {
    try query_cancel.check();
    try vector.validateNormalized(query);
    const snapshot = blk: {
        db.lock();
        defer db.mutex.unlock();
        const info = (try activeSemanticInfoLocked()) orelse return null;
        const path = db.db_path_owned orelse return error.NotOpen;
        break :blk .{ .info = info, .path = try std.heap.c_allocator.dupeSentinel(u8, path, 0) };
    };
    defer std.heap.c_allocator.free(snapshot.path);
    const info = snapshot.info;
    if (query.len != info.dimension) return error.DimensionMismatch;
    if (k == 0) return .{ .model_id = info.model_id, .connection_serial = info.connection_serial, .generation = info.generation, .matches = try allocator.alloc(vector.Match, 0) };
    const result = blk: {
        semantic_reader_mutex.lock();
        defer semantic_reader_mutex.unlock();
        try query_cancel.check();
        const reader = try semanticReaderLocked(snapshot.path, info.connection_serial);
        if (c.sqlite3_exec(reader, "BEGIN DEFERRED;", null, null, null) != c.SQLITE_OK) return error.PragmaFailed;
        defer rollbackSemanticReader(reader);
        // Finalize every statement BEFORE returning the reader to another caller.
        break :blk try retrieveVectors(allocator, reader, info, query, filter, k, mode);
    };
    errdefer allocator.free(result.matches);
    try query_cancel.check();
    db.lock();
    const current = activeSemanticInfoLocked() catch null;
    db.mutex.unlock();
    if (current == null or current.?.connection_serial != info.connection_serial or current.?.model_id != info.model_id) return error.StaleSemanticSnapshot;
    return result;
}

fn retrieveVectors(allocator: std.mem.Allocator, reader: *c.sqlite3, info: SemanticInfo, query: []const f32, filter: vector.Filter, k: usize, mode: VectorRetrievalMode) !StreamingVectorMatches {
    const state = try db.prepareOn(reader, "SELECT generation FROM semantic_state WHERE singleton=1 AND active_model_id=?");
    defer _ = c.sqlite3_finalize(state);
    try db.bindInt64(state, 1, info.model_id);
    if (c.sqlite3_step(state) != c.SQLITE_ROW) return error.StaleSemanticSnapshot;
    const read_generation = c.sqlite3_column_int64(state, 0);
    const filtered = filter.hasAny();
    const has_text_filter = !filter.text.isEmpty();
    var use_quantized = mode == .quantized and k <= SQ8_MAX_SEED / 4;
    if (mode == .auto and k <= SQ8_MAX_SEED / 4) {
        const counts = try db.prepareOn(reader, "SELECT embedded_count,quantized_count FROM embedding_models WHERE id=?");
        defer _ = c.sqlite3_finalize(counts);
        try db.bindInt64(counts, 1, info.model_id);
        if (c.sqlite3_step(counts) != c.SQLITE_ROW) return error.StaleSemanticSnapshot;
        const count = c.sqlite3_column_int64(counts, 0);
        // A damaged/incomplete derived index falls back to canonical exact.
        use_quantized = count >= SQ8_MIN_ROWS and count == c.sqlite3_column_int64(counts, 1);
        if (use_quantized and filtered) {
            // Stop at the crossover instead of counting a whole matching corpus.
            // Read only identities, never canonical Float32 payloads, in this probe.
            var pop_buf: [1024]u8 = undefined;
            const pop_sql = try vectorPopulationSql(&pop_buf, filter);
            const population = try db.prepareOn(reader, pop_sql);
            defer _ = c.sqlite3_finalize(population);
            try bindVectorFilter(population, info.model_id, filter);
            try db.bindInt(population, 5, SQ8_MIN_ROWS);
            const rc = c.sqlite3_step(population);
            try query_cancel.check();
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            use_quantized = c.sqlite3_column_int64(population, 0) >= SQ8_MIN_ROWS;
        }
    }
    if (use_quantized and filter.text.isEmpty()) {
        if (try retrievePackedVectors(allocator, reader, info, query, filter, k, read_generation)) |result| return result;
    }
    // ponytail: SQ8 still scans O(N*d) compact codes. Seed a bounded heap, then
    // use conservative error bounds to score any ambiguous candidates exactly.
    const capacity = if (use_quantized) @max(k * 4, 128) else k;
    const top = try allocator.alloc(vector.Match, capacity);
    errdefer allocator.free(top);
    var count: usize = 0;
    var scanned: usize = 0;
    var reranked: usize = 0;
    var refinement_scanned: usize = 0;
    var maximum_error: f32 = 0;
    var discarded_score = -std.math.inf(f32);
    const rounding_margin = vector.dotRoundingMargin(info.dimension);
    var scan_buf: [1536]u8 = undefined;
    const sql = if (use_quantized)
        try vectorScanSql(&scan_buf, "semantic_sq8", "code", filter)
    else
        try vectorScanSql(&scan_buf, "file_embeddings", "vector", filter);
    const stmt = try db.prepareOn(reader, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindVectorFilter(stmt, info.model_id, filter);
    const decoded = try allocator.alloc(f32, info.dimension);
    defer allocator.free(decoded);
    while (true) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        try query_cancel.check();
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        if (has_text_filter and !filter.text.matches(db.columnTextSlice(stmt, 3), db.columnTextSlice(stmt, 4), db.columnTextSlice(stmt, 5))) continue;
        const raw_id = c.sqlite3_column_int64(stmt, 0);
        if (raw_id <= 0 or raw_id > std.math.maxInt(i32)) return error.ResultIdOverflow;
        const blob = c.sqlite3_column_blob(stmt, 1) orelse return error.InvalidStoredVector;
        const byte_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
        const bytes = @as([*]const u8, @ptrCast(blob))[0..byte_len];
        const score = if (use_quantized) try vector.quantizedDot(query, bytes) else exact: {
            try vector.decodeNormalizedInto(bytes, decoded);
            break :exact try vector.dot(query, decoded);
        };
        if (use_quantized) maximum_error = @max(maximum_error, try vector.quantizedError(bytes));
        const item = vector.Match{ .file_id = @intCast(raw_id), .score = score, .source_content_hash = c.sqlite3_column_int64(stmt, 2) };
        scanned += 1;
        offerVectorMatch(top, &count, item, &discarded_score);
    }
    if (use_quantized) {
        // The same read transaction supplies both codes and original vectors.
        const rerank = try db.prepareOn(reader, "SELECT vector FROM file_embeddings WHERE model_id=? AND file_id=?");
        defer _ = c.sqlite3_finalize(rerank);
        try db.bindInt64(rerank, 1, info.model_id);
        const seed_ids = try rerankSeeds(allocator, rerank, top, &count, k, query, decoded);
        defer allocator.free(seed_ids);
        reranked = seed_ids.len;
        if (count > 0 and discarded_score + maximum_error + rounding_margin >= top[0].score) {
            // A fixed shortlist loses recall in dense/near-duplicate clusters.
            // Revisit compact codes only when an excluded vector could beat Kth.
            _ = c.sqlite3_reset(stmt);
            while (true) {
                try query_cancel.check();
                const rc = c.sqlite3_step(stmt);
                try query_cancel.check();
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) return error.StepFailed;
                if (has_text_filter and !filter.text.matches(db.columnTextSlice(stmt, 3), db.columnTextSlice(stmt, 4), db.columnTextSlice(stmt, 5))) continue;
                refinement_scanned += 1;
                const blob = c.sqlite3_column_blob(stmt, 1) orelse return error.InvalidStoredVector;
                const length: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
                const bytes = @as([*]const u8, @ptrCast(blob))[0..length];
                const upper = try vector.quantizedDot(query, bytes) + try vector.quantizedError(bytes) + rounding_margin;
                if (upper < top[0].score) continue;
                const id = c.sqlite3_column_int(stmt, 0); // Validated in the first pass of this same snapshot.
                if (std.mem.indexOfScalar(i32, seed_ids, id) != null) continue;
                const item = vector.Match{ .file_id = id, .score = try rerankVector(rerank, id, query, decoded), .source_content_hash = c.sqlite3_column_int64(stmt, 2) };
                reranked += 1;
                if (vectorMatchBetter(item, top[0])) {
                    top[0] = item;
                    vectorHeapSiftDown(top[0..count], 0);
                }
            }
        }
    }
    std.mem.sort(vector.Match, top[0..count], {}, struct {
        fn lessThan(_: void, a: vector.Match, b: vector.Match) bool {
            return vectorMatchBetter(a, b);
        }
    }.lessThan);
    return .{ .model_id = info.model_id, .connection_serial = info.connection_serial, .generation = read_generation, .matches = try allocator.realloc(top, @min(count, k)), .quantized = use_quantized, .scanned = scanned, .reranked = reranked, .refinement_scanned = refinement_scanned };
}

fn bindVectorFilter(stmt: *c.sqlite3_stmt, model_id: i64, filter: vector.Filter) !void {
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt(stmt, 2, filter.folder_id orelse -1);
    try db.bindInt(stmt, 3, filter.min_duration_ms);
    try db.bindInt(stmt, 4, if (filter.max_duration_ms == 0) std.math.maxInt(i32) else filter.max_duration_ms);
    try db.bindOptionalInt(stmt, 6, if (filter.category) |value| @intCast(value) else null);
    if (filter.hasAudioMeta()) {
        try db.bindOptionalInt(stmt, 7, if (filter.channels) |v| @intCast(v) else null);
        try db.bindOptionalInt(stmt, 8, if (filter.sample_rate) |v| @intCast(v) else null);
        try db.bindOptionalInt(stmt, 9, if (filter.bit_depth) |v| @intCast(v) else null);
    }
    if (filter.format_ext) |ext| try db.bindText(stmt, 10, ext);
    try db.bindTags(stmt, 11, 12, filter);
}

fn vectorExtraClauses(filter: vector.Filter) [3][]const u8 {
    return .{
        if (filter.hasAudioMeta()) " AND EXISTS(SELECT 1 FROM file_audio_metadata m WHERE m.file_id=f.id AND (?7 IS NULL OR m.channels=?7) AND (?8 IS NULL OR m.sample_rate=?8) AND (?9 IS NULL OR m.bit_depth=?9))" else "",
        if (filter.format_ext != null) " AND lower(substr(f.name,-length(?10)))=?10" else "",
        if (filter.tags != null) comptime db.tagClause("f.id", "11", "12") else "",
    };
}

fn vectorPopulationSql(buf: []u8, filter: vector.Filter) ![:0]const u8 {
    const extra = vectorExtraClauses(filter);
    const base = if (filter.folder_id != null)
        "SELECT COUNT(*) FROM (SELECT f.id FROM files f INDEXED BY idx_files_folder_duration CROSS JOIN file_embeddings e ON e.file_id=f.id WHERE f.folder_id=?2 AND f.duration_ms>=?3 AND f.duration_ms<=?4 AND e.model_id=?1 AND e.source_content_hash=f.content_hash AND (?6 IS NULL OR f.ucs_id=?6)"
    else if (filter.category != null and filter.min_duration_ms == 0 and filter.max_duration_ms == 0)
        "SELECT COUNT(*) FROM (SELECT f.id FROM files f INDEXED BY idx_files_ucs CROSS JOIN file_embeddings e ON e.file_id=f.id WHERE f.ucs_id=?6 AND f.duration_ms>=?3 AND f.duration_ms<=?4 AND e.model_id=?1 AND e.source_content_hash=f.content_hash AND ?2<0"
    else
        "SELECT COUNT(*) FROM (SELECT f.id FROM files f INDEXED BY idx_files_duration CROSS JOIN file_embeddings e ON e.file_id=f.id WHERE f.duration_ms>=?3 AND f.duration_ms<=?4 AND e.model_id=?1 AND e.source_content_hash=f.content_hash AND ?2<0 AND (?6 IS NULL OR f.ucs_id=?6)";
    return std.mem.printSentinel(buf, "{s}{s}{s}{s} LIMIT ?5)", .{ base, extra[0], extra[1], extra[2] }, 0);
}

fn vectorScanSql(buf: []u8, comptime table: []const u8, comptime payload: []const u8, filter: vector.Filter) ![:0]const u8 {
    const extra = vectorExtraClauses(filter);
    const projection = if (!filter.text.isEmpty())
        "SELECT f.id,e." ++ payload ++ ",f.content_hash,f.name,f.path,f.search_text FROM "
    else
        "SELECT f.id,e." ++ payload ++ ",f.content_hash FROM ";
    const predicate = " WHERE e.model_id=?1 AND e.source_content_hash=f.content_hash AND f.duration_ms>=?3 AND f.duration_ms<=?4 AND (?6 IS NULL OR f.ucs_id=?6)";
    const base = if (filter.folder_id != null)
        try std.fmt.bufPrint(buf[0..768], "{s}files f INDEXED BY idx_files_folder_duration CROSS JOIN " ++ table ++ " e ON e.file_id=f.id" ++ predicate ++ " AND f.folder_id=?2", .{projection})
    else if (filter.category != null and filter.min_duration_ms == 0 and filter.max_duration_ms == 0)
        try std.fmt.bufPrint(buf[0..768], "{s}files f INDEXED BY idx_files_ucs CROSS JOIN " ++ table ++ " e ON e.file_id=f.id WHERE e.model_id=?1 AND e.source_content_hash=f.content_hash AND f.duration_ms>=?3 AND f.duration_ms<=?4 AND f.ucs_id=?6 AND ?2<0", .{projection})
    else if (filter.min_duration_ms > 0 or filter.max_duration_ms != 0)
        try std.fmt.bufPrint(buf[0..768], "{s}files f INDEXED BY idx_files_duration CROSS JOIN " ++ table ++ " e ON e.file_id=f.id" ++ predicate ++ " AND ?2<0", .{projection})
    else
        try std.fmt.bufPrint(buf[0..768], "{s}" ++ table ++ " e NOT INDEXED CROSS JOIN files f ON f.id=e.file_id" ++ predicate ++ " AND ?2<0", .{projection});
    return std.mem.printSentinel(buf[768..], "{s}{s}{s}{s}", .{ base, extra[0], extra[1], extra[2] }, 0);
}

fn offerVectorMatch(top: []vector.Match, count: *usize, item: vector.Match, discarded_score: *f32) void {
    if (count.* < top.len) {
        top[count.*] = item;
        vectorHeapSiftUp(top[0 .. count.* + 1], count.*);
        count.* += 1;
    } else if (vectorMatchBetter(item, top[0])) {
        discarded_score.* = @max(discarded_score.*, top[0].score);
        top[0] = item;
        vectorHeapSiftDown(top[0..count.*], 0);
    } else {
        discarded_score.* = @max(discarded_score.*, item.score);
    }
}

/// Replaces approximate seed scores with exact Float32 scores and keeps only
/// the exact top-K in `top`. Returns the reranked seed IDs.
fn rerankSeeds(allocator: std.mem.Allocator, rerank: *c.sqlite3_stmt, top: []vector.Match, count: *usize, k: usize, query: []const f32, decoded: []f32) ![]i32 {
    const seed_ids = try allocator.alloc(i32, count.*);
    errdefer allocator.free(seed_ids);
    for (top[0..count.*], seed_ids) |*item, *id| {
        id.* = item.file_id;
        item.score = try rerankVector(rerank, item.file_id, query, decoded);
    }
    var parent = count.* / 2;
    while (parent > 0) {
        parent -= 1;
        vectorHeapSiftDown(top[0..count.*], parent);
    }
    while (count.* > k) {
        count.* -= 1;
        top[0] = top[count.*];
        vectorHeapSiftDown(top[0..count.*], 0);
    }
    return seed_ids;
}

/// One packed-scan candidate kept for the exact second pass, so ambiguous
/// candidates are found without stepping SQLite again.
const PackedCandidate = struct { file_id: i32, upper: f32, source_content_hash: i64 };

/// Packed SQ8 retrieval over `semantic_sq8_blocks` for unfiltered and broad
/// SQL-filtered queries, with dirty blocks read row by row from `semantic_sq8`
/// in the same read transaction. Returns null when too few blocks are packed.
fn retrievePackedVectors(allocator: std.mem.Allocator, reader: *c.sqlite3, info: SemanticInfo, query: []const f32, filter: vector.Filter, k: usize, read_generation: i64) !?StreamingVectorMatches {
    var dirty: std.ArrayList(i64) = .empty;
    defer dirty.deinit(allocator);
    {
        const stmt = try db.prepareOn(reader, "SELECT block_no FROM semantic_sq8_dirty WHERE model_id=? ORDER BY block_no");
        defer _ = c.sqlite3_finalize(stmt);
        try db.bindInt64(stmt, 1, info.model_id);
        while (true) {
            try query_cancel.check();
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            try dirty.append(allocator, c.sqlite3_column_int64(stmt, 0));
        }
    }
    const packed_blocks = blk: {
        const stmt = try db.prepareOn(reader, "SELECT COUNT(*) FROM semantic_sq8_blocks WHERE model_id=?");
        defer _ = c.sqlite3_finalize(stmt);
        try db.bindInt64(stmt, 1, info.model_id);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
        break :blk @as(usize, @intCast(c.sqlite3_column_int64(stmt, 0)));
    };
    // Each dirty block costs a range query; past a quarter, one row scan is simpler.
    if (packed_blocks == 0 or dirty.items.len * 4 > packed_blocks) return null;

    var eligible_list: std.ArrayList(i32) = .empty;
    defer eligible_list.deinit(allocator);
    const has_eligible = filter.hasSqlFilter();
    if (has_eligible) {
        const extra = vectorExtraClauses(filter);
        var elig_buf: [1024]u8 = undefined;
        const elig_sql = try std.mem.printSentinel(
            &elig_buf,
            "SELECT f.id FROM files f WHERE ?1>=0 AND (?2<0 OR f.folder_id=?2) AND f.duration_ms>=?3 AND f.duration_ms<=?4 AND (?6 IS NULL OR f.ucs_id=?6){s}{s}{s} ORDER BY f.id",
            .{ extra[0], extra[1], extra[2] },
            0,
        );
        const elig_stmt = try db.prepareOn(reader, elig_sql);
        defer _ = c.sqlite3_finalize(elig_stmt);
        try bindVectorFilter(elig_stmt, info.model_id, filter);
        while (true) {
            try query_cancel.check();
            const rc = c.sqlite3_step(elig_stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const raw_id = c.sqlite3_column_int64(elig_stmt, 0);
            if (raw_id > 0 and raw_id <= std.math.maxInt(i32)) try eligible_list.append(allocator, @intCast(raw_id));
        }
        if (eligible_list.items.len == 0) {
            return .{ .model_id = info.model_id, .connection_serial = info.connection_serial, .generation = read_generation, .matches = try allocator.alloc(vector.Match, 0), .quantized = true, .packed_blocks = true };
        }
    }
    const eligible: ?[]const i32 = if (has_eligible) eligible_list.items else null;

    const stride = info.dimension + 8;
    const top = try allocator.alloc(vector.Match, @max(k * 4, 128));
    errdefer allocator.free(top);
    var count: usize = 0;
    // Callers hold semantic_reader_mutex (see streamActiveVectorTopKWithMode).
    const candidates = &packed_candidates;
    candidates.clearRetainingCapacity();
    var maximum_error: f32 = 0;
    var discarded_score = -std.math.inf(f32);
    const rounding_margin = vector.dotRoundingMargin(info.dimension);

    const Scan = struct {
        fn offer(list: *std.ArrayList(PackedCandidate), gpa: std.mem.Allocator, heap: []vector.Match, heap_count: *usize, discarded: *f32, max_error: *f32, q: []const f32, id: i32, hash: i64, bytes: []const u8) !void {
            const score = try vector.quantizedDot(q, bytes);
            const err = try vector.quantizedError(bytes);
            max_error.* = @max(max_error.*, err);
            try list.append(gpa, .{ .file_id = id, .upper = score + err, .source_content_hash = hash });
            offerVectorMatch(heap, heap_count, .{ .file_id = id, .score = score, .source_content_hash = hash }, discarded);
        }

        fn containsSorted(sorted: []const i32, target: i32) bool {
            var lo: usize = 0;
            var hi: usize = sorted.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (sorted[mid] < target) lo = mid + 1 else hi = mid;
            }
            return lo < sorted.len and sorted[lo] == target;
        }
    };

    {
        const blocks = try db.prepareOn(reader, "SELECT block_no,ids,hashes,codes FROM semantic_sq8_blocks WHERE model_id=? ORDER BY block_no");
        defer _ = c.sqlite3_finalize(blocks);
        try db.bindInt64(blocks, 1, info.model_id);
        var dirty_index: usize = 0;
        var elig_pos: usize = 0;
        while (true) {
            try query_cancel.check();
            const rc = c.sqlite3_step(blocks);
            try query_cancel.check();
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const block_no = c.sqlite3_column_int64(blocks, 0);
            while (dirty_index < dirty.items.len and dirty.items[dirty_index] < block_no) dirty_index += 1;
            if (dirty_index < dirty.items.len and dirty.items[dirty_index] == block_no) continue;
            if (eligible) |elig| {
                const block_start = block_no * semantic_blocks.BLOCK_FILES;
                const block_end = (block_no + 1) * semantic_blocks.BLOCK_FILES;
                while (elig_pos < elig.len and elig[elig_pos] < block_start) elig_pos += 1;
                if (elig_pos >= elig.len) break;
                if (elig[elig_pos] >= block_end) continue;
            }
            const ids = columnBytes(blocks, 1);
            const hashes = columnBytes(blocks, 2);
            const codes = columnBytes(blocks, 3);
            const n = ids.len / 4;
            if (ids.len % 4 != 0 or hashes.len != n * 8 or codes.len != n * stride) return error.InvalidStoredVector;
            for (0..n) |i| {
                const id = std.mem.readInt(i32, ids[i * 4 ..][0..4], .little);
                if (id <= 0 or @divTrunc(@as(i64, id), semantic_blocks.BLOCK_FILES) != block_no) return error.InvalidStoredVector;
                if (eligible) |elig| {
                    while (elig_pos < elig.len and elig[elig_pos] < id) elig_pos += 1;
                    if (elig_pos >= elig.len or elig[elig_pos] != id) continue;
                    elig_pos += 1;
                }
                const hash = std.mem.readInt(i64, hashes[i * 8 ..][0..8], .little);
                try Scan.offer(candidates, std.heap.c_allocator, top, &count, &discarded_score, &maximum_error, query, id, hash, codes[i * stride ..][0..stride]);
            }
        }
    }
    {
        const rows = try db.prepareOn(reader, "SELECT f.id,e.code,f.content_hash FROM semantic_sq8 e CROSS JOIN files f ON f.id=e.file_id WHERE e.model_id=?1 AND e.file_id>=?2 AND e.file_id<?3 AND e.source_content_hash=f.content_hash");
        defer _ = c.sqlite3_finalize(rows);
        try db.bindInt64(rows, 1, info.model_id);
        for (dirty.items) |block_no| {
            _ = c.sqlite3_reset(rows);
            try db.bindInt64(rows, 2, block_no * semantic_blocks.BLOCK_FILES);
            try db.bindInt64(rows, 3, (block_no + 1) * semantic_blocks.BLOCK_FILES);
            while (true) {
                try query_cancel.check();
                const rc = c.sqlite3_step(rows);
                try query_cancel.check();
                if (rc == c.SQLITE_DONE) break;
                if (rc != c.SQLITE_ROW) return error.StepFailed;
                const raw_id = c.sqlite3_column_int64(rows, 0);
                if (raw_id <= 0 or raw_id > std.math.maxInt(i32)) return error.ResultIdOverflow;
                const id: i32 = @intCast(raw_id);
                if (eligible) |elig| if (!Scan.containsSorted(elig, id)) continue;
                try Scan.offer(candidates, std.heap.c_allocator, top, &count, &discarded_score, &maximum_error, query, id, c.sqlite3_column_int64(rows, 2), columnBytes(rows, 1));
            }
        }
    }

    const rerank = try db.prepareOn(reader, "SELECT vector FROM file_embeddings WHERE model_id=? AND file_id=?");
    defer _ = c.sqlite3_finalize(rerank);
    try db.bindInt64(rerank, 1, info.model_id);
    const decoded = try allocator.alloc(f32, info.dimension);
    defer allocator.free(decoded);
    const seed_ids = try rerankSeeds(allocator, rerank, top, &count, k, query, decoded);
    defer allocator.free(seed_ids);
    var reranked = seed_ids.len;
    var refinement_scanned: usize = 0;
    if (count > 0 and discarded_score + maximum_error + rounding_margin >= top[0].score) {
        // Same recall bound as the row path, applied to the remembered scores.
        refinement_scanned = candidates.items.len;
        for (candidates.items) |candidate| {
            if (candidate.upper + rounding_margin < top[0].score) continue;
            if (std.mem.indexOfScalar(i32, seed_ids, candidate.file_id) != null) continue;
            const item = vector.Match{ .file_id = candidate.file_id, .score = try rerankVector(rerank, candidate.file_id, query, decoded), .source_content_hash = candidate.source_content_hash };
            reranked += 1;
            if (vectorMatchBetter(item, top[0])) {
                top[0] = item;
                vectorHeapSiftDown(top[0..count], 0);
            }
        }
    }
    std.mem.sort(vector.Match, top[0..count], {}, struct {
        fn lessThan(_: void, a: vector.Match, b: vector.Match) bool {
            return vectorMatchBetter(a, b);
        }
    }.lessThan);
    return .{ .model_id = info.model_id, .connection_serial = info.connection_serial, .generation = read_generation, .matches = try allocator.realloc(top, @min(count, k)), .quantized = true, .packed_blocks = true, .scanned = candidates.items.len, .reranked = reranked, .refinement_scanned = refinement_scanned };
}

fn columnBytes(stmt: *c.sqlite3_stmt, column: c_int) []const u8 {
    const blob = c.sqlite3_column_blob(stmt, column) orelse return &.{};
    return @as([*]const u8, @ptrCast(blob))[0..@intCast(c.sqlite3_column_bytes(stmt, column))];
}

/// Packs the active model's dirty SQ8 blocks once it has no pending
/// embeddings, so bulk refinement does not rewrite a block per file. Unpacked
/// blocks stay correct through row scans; this only restores the fast path.
/// Whether any file still awaits an embedding for `model_id`.
pub fn hasPendingEmbeddings(model_id: i64) !bool {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT EXISTS(SELECT 1 FROM pending_embeddings WHERE model_id=?)");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(stmt, 0) != 0;
}

pub fn isFilePendingForModel(model_id: i64, file_id: i32) !bool {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT EXISTS(SELECT 1 FROM pending_embeddings WHERE model_id=? AND file_id=?)");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt(stmt, 2, file_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(stmt, 0) != 0;
}

/// Loads one file's normalized active-model embedding if its `source_content_hash`
/// matches the current `files` row. Avoids scanning or loading the vector catalog.
pub fn loadActiveEmbeddingForFile(allocator: std.mem.Allocator, file_id: i32) !?[]f32 {
    db.lock();
    defer db.mutex.unlock();
    const info = (try activeSemanticInfoLocked()) orelse return null;
    const stmt = try db.prepareLocked("SELECT e.vector FROM file_embeddings e JOIN files f ON f.id=e.file_id AND f.content_hash=e.source_content_hash WHERE e.model_id=? AND e.file_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, info.model_id);
    try db.bindInt(stmt, 2, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    const blob = c.sqlite3_column_blob(stmt, 0) orelse return error.InvalidStoredVector;
    const length: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
    const decoded = try allocator.alloc(f32, info.dimension);
    errdefer allocator.free(decoded);
    try vector.decodeNormalizedInto(@as([*]const u8, @ptrCast(blob))[0..length], decoded);
    return decoded;
}

pub fn packSemanticBlocks() !usize {
    db.lock();
    defer db.mutex.unlock();
    return packSemanticBlocksLocked();
}

pub fn packSemanticBlocksLocked() !usize {
    const h = try db.handleLocked();
    const model = blk: {
        const stmt = try db.prepareOn(h, "SELECT m.id,m.dimension FROM semantic_state s JOIN embedding_models m ON m.id=s.active_model_id WHERE s.singleton=1");
        defer _ = c.sqlite3_finalize(stmt);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return 0;
        break :blk .{ .id = c.sqlite3_column_int64(stmt, 0), .stride = @as(usize, @intCast(c.sqlite3_column_int64(stmt, 1))) + 8 };
    };
    // Pack each block once its own file range has no pending embeddings, so
    // long refinement runs pack finished blocks without repacking a block per
    // new embedding. Dirty blocks are served by the row scan meanwhile.
    const next = try db.prepareOn(h, std.fmt.comptimePrint("SELECT d.block_no FROM semantic_sq8_dirty d WHERE d.model_id=?1 AND NOT EXISTS(SELECT 1 FROM pending_embeddings p WHERE p.model_id=?1 AND p.file_id>=d.block_no*{d} AND p.file_id<(d.block_no+1)*{d}) ORDER BY d.block_no LIMIT 1", .{ semantic_blocks.BLOCK_FILES, semantic_blocks.BLOCK_FILES }));
    defer _ = c.sqlite3_finalize(next);
    const rows = try db.prepareOn(h, "SELECT e.file_id,f.content_hash,e.code FROM semantic_sq8 e CROSS JOIN files f ON f.id=e.file_id WHERE e.model_id=?1 AND e.file_id>=?2 AND e.file_id<?3 AND e.source_content_hash=f.content_hash ORDER BY e.file_id");
    defer _ = c.sqlite3_finalize(rows);
    const store = try db.prepareOn(h, "INSERT OR REPLACE INTO semantic_sq8_blocks(model_id,block_no,ids,hashes,codes) VALUES(?,?,?,?,?)");
    defer _ = c.sqlite3_finalize(store);
    const remove = try db.prepareOn(h, "DELETE FROM semantic_sq8_blocks WHERE model_id=?1 AND block_no=?2");
    defer _ = c.sqlite3_finalize(remove);
    const clean = try db.prepareOn(h, "DELETE FROM semantic_sq8_dirty WHERE model_id=?1 AND block_no=?2");
    defer _ = c.sqlite3_finalize(clean);
    const allocator = std.heap.c_allocator;
    var ids: std.ArrayList(u8) = .empty;
    defer ids.deinit(allocator);
    var hashes: std.ArrayList(u8) = .empty;
    defer hashes.deinit(allocator);
    var codes: std.ArrayList(u8) = .empty;
    defer codes.deinit(allocator);
    var packed_count: usize = 0;
    while (true) {
        _ = c.sqlite3_reset(next);
        try db.bindInt64(next, 1, model.id);
        const next_rc = c.sqlite3_step(next);
        if (next_rc == c.SQLITE_DONE) break;
        if (next_rc != c.SQLITE_ROW) return error.StepFailed;
        const block_no = c.sqlite3_column_int64(next, 0);
        _ = c.sqlite3_reset(next);
        // One short transaction per block keeps the writer lock brief.
        try db.execOn(h, "BEGIN IMMEDIATE;");
        errdefer db.execOn(h, "ROLLBACK;") catch {};
        ids.clearRetainingCapacity();
        hashes.clearRetainingCapacity();
        codes.clearRetainingCapacity();
        _ = c.sqlite3_reset(rows);
        try db.bindInt64(rows, 1, model.id);
        try db.bindInt64(rows, 2, block_no * semantic_blocks.BLOCK_FILES);
        try db.bindInt64(rows, 3, (block_no + 1) * semantic_blocks.BLOCK_FILES);
        while (true) {
            const rc = c.sqlite3_step(rows);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const code = columnBytes(rows, 2);
            if (code.len != model.stride) return error.InvalidStoredVector;
            var id_bytes: [4]u8 = undefined;
            std.mem.writeInt(i32, &id_bytes, @intCast(c.sqlite3_column_int64(rows, 0)), .little);
            var hash_bytes: [8]u8 = undefined;
            std.mem.writeInt(i64, &hash_bytes, c.sqlite3_column_int64(rows, 1), .little);
            try ids.appendSlice(allocator, &id_bytes);
            try hashes.appendSlice(allocator, &hash_bytes);
            try codes.appendSlice(allocator, code);
        }
        _ = c.sqlite3_reset(rows);
        const write = if (ids.items.len == 0) remove else store;
        _ = c.sqlite3_reset(write);
        try db.bindInt64(write, 1, model.id);
        try db.bindInt64(write, 2, block_no);
        if (ids.items.len != 0) {
            if (c.sqlite3_bind_blob(write, 3, ids.items.ptr, @intCast(ids.items.len), null) != c.SQLITE_OK or
                c.sqlite3_bind_blob(write, 4, hashes.items.ptr, @intCast(hashes.items.len), null) != c.SQLITE_OK or
                c.sqlite3_bind_blob(write, 5, codes.items.ptr, @intCast(codes.items.len), null) != c.SQLITE_OK) return error.BindFailed;
        }
        if (c.sqlite3_step(write) != c.SQLITE_DONE) return error.StepFailed;
        _ = c.sqlite3_reset(write);
        _ = c.sqlite3_reset(clean);
        try db.bindInt64(clean, 1, model.id);
        try db.bindInt64(clean, 2, block_no);
        if (c.sqlite3_step(clean) != c.SQLITE_DONE) return error.StepFailed;
        _ = c.sqlite3_reset(clean);
        try db.execOn(h, "COMMIT;");
        packed_count += 1;
    }
    return packed_count;
}

fn rerankVector(stmt: *c.sqlite3_stmt, id: i32, query: []const f32, decoded: []f32) !f32 {
    try query_cancel.check();
    _ = c.sqlite3_reset(stmt);
    try db.bindInt(stmt, 2, id);
    const rc = c.sqlite3_step(stmt);
    try query_cancel.check();
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    const blob = c.sqlite3_column_blob(stmt, 0) orelse return error.InvalidStoredVector;
    const length: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
    try vector.decodeNormalizedInto(@as([*]const u8, @ptrCast(blob))[0..length], decoded);
    return vector.dot(query, decoded);
}

fn vectorMatchBetter(a: vector.Match, b: vector.Match) bool {
    if (a.score != b.score) return a.score > b.score;
    return a.file_id < b.file_id;
}

fn vectorMatchWorse(a: vector.Match, b: vector.Match) bool {
    return vectorMatchBetter(b, a);
}

fn vectorHeapSiftUp(heap: []vector.Match, start: usize) void {
    var child = start;
    while (child > 0) {
        const parent = (child - 1) / 2;
        if (!vectorMatchWorse(heap[child], heap[parent])) break;
        std.mem.swap(vector.Match, &heap[child], &heap[parent]);
        child = parent;
    }
}

fn vectorHeapSiftDown(heap: []vector.Match, start: usize) void {
    var parent = start;
    while (true) {
        const left = parent * 2 + 1;
        if (left >= heap.len) break;
        const right = left + 1;
        const worse_child = if (right < heap.len and vectorMatchWorse(heap[right], heap[left])) right else left;
        if (!vectorMatchWorse(heap[worse_child], heap[parent])) break;
        std.mem.swap(vector.Match, &heap[parent], &heap[worse_child]);
        parent = worse_child;
    }
}

pub fn candidatesForSemanticIds(allocator: std.mem.Allocator, ids: []const i32, model_id: i64, serial: u64) ![]Candidate {
    if (ids.len == 0) return allocator.alloc(Candidate, 0);
    db.lock();
    defer db.mutex.unlock();
    if (serial != db.connection_serial) return error.StaleSemanticSnapshot;
    var rows: std.ArrayList(Candidate) = .empty;
    errdefer rows.deinit(allocator);

    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    try sql.appendSlice(allocator, "SELECT f.id,f.folder_id,f.path,f.name,f.duration_ms,f.content_hash,f.search_text,0.0 " ++
        "FROM files f JOIN semantic_state s ON s.singleton=1 AND s.active_model_id=? " ++
        "JOIN file_embeddings e ON e.file_id=f.id AND e.model_id=? AND e.source_content_hash=f.content_hash WHERE f.id IN (");
    for (ids, 0..) |_, index| {
        if (index > 0) try sql.append(allocator, ',');
        try sql.append(allocator, '?');
    }
    try sql.append(allocator, ')');
    const sql_z = try sql.toOwnedSliceSentinel(allocator, 0);
    defer allocator.free(sql_z);
    const stmt = try db.prepareLocked(sql_z.ptr);
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, model_id);
    try db.bindInt64(stmt, 2, model_id);
    for (ids, 0..) |id, index| try db.bindInt(stmt, @intCast(index + 3), id);
    while (true) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        var row = Candidate{};
        row.file_id = c.sqlite3_column_int(stmt, 0);
        row.folder_id = c.sqlite3_column_int(stmt, 1);
        db.copyText(stmt, 2, &row.path);
        db.copyText(stmt, 3, &row.name);
        row.duration_ms = c.sqlite3_column_int(stmt, 4);
        row.content_hash = c.sqlite3_column_int64(stmt, 5);
        db.copyText(stmt, 6, &row.search_text);
        try rows.append(allocator, row);
    }
    return rows.toOwnedSlice(allocator);
}

test "SQ8 indexed retrieval reranks exactly, filters early, maintains identity, migrates and recovers after interruption" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/sq8.sqlite", .{root}, 0);
    defer allocator.free(path);
    const backup_path = try std.fmt.allocPrint(allocator, "{s}/backup.sqlite", .{root});
    defer allocator.free(backup_path);
    try db.open(allocator, path);
    defer db.close();
    try db.insertSyntheticBenchmarkFiles(SQ8_MIN_ROWS);
    _ = try setSemanticModel("test/sq8-v1", 16);
    var rng = std.Random.DefaultPrng.init(1234);
    var values: [16]f32 = undefined;
    for (0..SQ8_MIN_ROWS) |i| {
        for (&values) |*value| value.* = rng.random().float(f32) * 2 - 1;
        try vector.normalize(&values);
        try upsertSemanticEmbedding(allocator, @intCast(i + 1), @intCast(i + 1), &values);
    }
    const query = values;
    const info = (try activeSemanticInfo()).?;
    const reader = try semanticReaderLocked(path, info.connection_serial);
    const Hooks = struct {
        fn mustNotEncode(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
            c.sqlite3_result_error(context, "Query recomputed SQ8 instead of reading the covering index", -1);
        }
        fn cancelDuringScan(_: ?*anyopaque) callconv(.c) c_int {
            query_cancel.current.?.cancel();
            return 1;
        }
        fn compare(expected: []const vector.Match, actual: []const vector.Match) !void {
            try std.testing.expectEqual(expected.len, actual.len);
            for (expected, actual) |a, b| {
                try std.testing.expectEqual(a.file_id, b.file_id);
                try std.testing.expectEqual(a.score, b.score);
            }
        }
    };
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(reader, "ws_sq8_v1", 1, c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC | c.SQLITE_INNOCUOUS, null, Hooks.mustNotEncode, null, null, null));
    const exact = (try streamActiveVectorTopKWithMode(allocator, &query, .{}, 20, .exact)).?;
    defer allocator.free(exact.matches);
    const compact = (try streamActiveVectorTopK(allocator, &query, .{}, 20)).?;
    defer allocator.free(compact.matches);
    try std.testing.expect(compact.quantized);
    try std.testing.expectEqual(@as(usize, 128), compact.reranked);
    try Hooks.compare(exact.matches, compact.matches);
    for ([_]vector.Filter{ .{ .folder_id = 0 }, .{ .min_duration_ms = 101, .max_duration_ms = 105 } }) |filter| {
        const filtered = (try streamActiveVectorTopK(allocator, &query, filter, 20)).?;
        defer allocator.free(filtered.matches);
        const filtered_sq8 = (try streamActiveVectorTopKWithMode(allocator, &query, filter, 20, .quantized)).?;
        defer allocator.free(filtered_sq8.matches);
        try std.testing.expect(!filtered.quantized);
        try std.testing.expectEqual(@as(usize, 5), filtered.scanned);
        try Hooks.compare(filtered.matches, filtered_sq8.matches);
    }
    // A broad duration or folder filter must use compact retrieval, while a
    // small matching population still benefits from exact canonical reads.
    const broad_duration: vector.Filter = .{ .min_duration_ms = 100, .max_duration_ms = 100_000 };
    const broad = (try streamActiveVectorTopK(allocator, &query, broad_duration, 20)).?;
    defer allocator.free(broad.matches);
    try std.testing.expect(broad.quantized);
    try Hooks.compare(exact.matches, broad.matches);
    try db.execLocked("UPDATE files SET folder_id=7;");
    const broad_folder: vector.Filter = .{ .folder_id = 7, .max_duration_ms = 100_000 };
    const scoped = (try streamActiveVectorTopK(allocator, &query, broad_folder, 20)).?;
    defer allocator.free(scoped.matches);
    try std.testing.expect(scoped.quantized);
    try Hooks.compare(exact.matches, scoped.matches);
    try db.execLocked("DELETE FROM semantic_sq8 WHERE file_id=1;");
    const incomplete = (try streamActiveVectorTopK(allocator, &query, broad_folder, 20)).?;
    defer allocator.free(incomplete.matches);
    try std.testing.expect(!incomplete.quantized);
    try Hooks.compare(exact.matches, incomplete.matches);
    try upsertSemanticEmbedding(allocator, 1, 1, &query);
    // SQLite maintains codes on UPDATE and backup/restore, not application hooks.
    try upsertSemanticEmbedding(allocator, 1, 1, &query);
    // Derived codes from a backup are rebuilt rather than trusted.
    try db.execLocked("UPDATE semantic_sq8 SET code=zeroblob(24) WHERE file_id=1;");
    try db.backup.backupTo(backup_path);
    try db.execLocked("UPDATE files SET content_hash=-1 WHERE id=1;");
    const stale = (try streamActiveVectorTopKWithMode(allocator, &query, .{}, 1, .quantized)).?;
    defer allocator.free(stale.matches);
    try std.testing.expectEqual(@as(i32, SQ8_MIN_ROWS), stale.matches[0].file_id);
    try db.backup.restoreFrom(backup_path);
    const restored = (try streamActiveVectorTopKWithMode(allocator, &query, .{}, 1, .quantized)).?;
    defer allocator.free(restored.matches);
    try std.testing.expectEqual(@as(i32, 1), restored.matches[0].file_id);
    _ = try setSemanticModel("test/other-sq8-model", 16);
    const empty = (try streamActiveVectorTopKWithMode(allocator, &query, .{}, 20, .quantized)).?;
    defer allocator.free(empty.matches);
    try std.testing.expectEqual(@as(usize, 0), empty.matches.len);
    _ = try setSemanticModel("test/sq8-v1", 16);
    try db.execLocked("DELETE FROM files WHERE id=1;");
    // Existing v10 catalogs are backfilled atomically without re-running CLAP.
    try db.execLocked(selects.dropForTests ++ category_schema.dropForTests ++ metadata_schema.dropForTests ++ move_schema.dropForTests ++ storage_schema.dropForTests ++ refinement_schema.dropForTests ++ optimization_schema.dropForTests ++ db.DROP_QUANTIZED_INDEX_SQL ++ "PRAGMA user_version=10;");
    db.close();
    try db.open(allocator, path);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    const reopened_info = (try activeSemanticInfo()).?;
    // Opening packed blocks; drop them so this exercises the row scan.
    try db.execLocked("DELETE FROM semantic_sq8_blocks;");
    const reused_reader = try semanticReaderLocked(path, reopened_info.connection_serial);
    var request: query_cancel.Request = .{};
    query_cancel.current = &request;
    defer query_cancel.current = null;
    c.sqlite3_progress_handler(reused_reader, 10_000, Hooks.cancelDuringScan, null);
    try std.testing.expectError(error.Cancelled, streamActiveVectorTopKWithMode(allocator, &query, .{}, 20, .quantized));
    try std.testing.expect(request.cancelled.load(.acquire));
    try std.testing.expect(c.sqlite3_get_autocommit(reused_reader) != 0);
    try std.testing.expect(c.sqlite3_next_stmt(reused_reader, null) == null);
    query_cancel.current = null;
    const recovered = (try streamActiveVectorTopKWithMode(allocator, &query, .{}, 20, .quantized)).?;
    defer allocator.free(recovered.matches);
    try std.testing.expectEqual(@as(i32, SQ8_MIN_ROWS), recovered.matches[0].file_id);
    try std.testing.expectEqual(SQ8_MIN_ROWS - 1, recovered.scanned);
    // Almost identical vectors collapse to the same SQ8 code. A fixed shortlist
    // misses true neighbors; error-bound refinement must recover the exact IDs.
    for (1..SQ8_MIN_ROWS) |i| {
        for (&values) |*value| value.* = 1 + rng.random().float(f32) * 0.001;
        try vector.normalize(&values);
        try upsertSemanticEmbedding(allocator, @intCast(i + 1), @intCast(i + 1), &values);
    }
    const dense_exact = (try streamActiveVectorTopKWithMode(allocator, &values, .{}, 20, .exact)).?;
    defer allocator.free(dense_exact.matches);
    const dense_sq8 = (try streamActiveVectorTopKWithMode(allocator, &values, .{}, 20, .quantized)).?;
    defer allocator.free(dense_sq8.matches);
    try std.testing.expectEqual(SQ8_MIN_ROWS - 1, dense_sq8.refinement_scanned);
    try std.testing.expectEqual(SQ8_MIN_ROWS - 1, dense_sq8.reranked);
    try Hooks.compare(dense_exact.matches, dense_sq8.matches);
    const dense_filtered = (try streamActiveVectorTopKWithMode(allocator, &values, broad_folder, 20, .quantized)).?;
    defer allocator.free(dense_filtered.matches);
    try std.testing.expectEqual(SQ8_MIN_ROWS - 1, dense_filtered.refinement_scanned);
    try Hooks.compare(dense_exact.matches, dense_filtered.matches);
    // Interrupt the bounded population probe itself, before vector retrieval.
    try db.execLocked("INSERT INTO files(folder_id,path,relative_path,name,search_text,duration_ms,content_hash,file_size,mtime_ns) VALUES(7,'/probe.wav','probe.wav','probe.wav','probe',1000,999,1,1);");
    try upsertSemanticEmbedding(allocator, SQ8_MIN_ROWS + 1, 999, &values);
    request = .{};
    query_cancel.current = &request;
    c.sqlite3_progress_handler(reused_reader, 100, Hooks.cancelDuringScan, null);
    try std.testing.expectError(error.Cancelled, streamActiveVectorTopK(allocator, &values, broad_folder, 20));
    try std.testing.expect(c.sqlite3_get_autocommit(reused_reader) != 0);
    try std.testing.expect(c.sqlite3_next_stmt(reused_reader, null) == null);
    query_cancel.current = null;
}

test "packed SQ8 blocks match exact retrieval and never serve stale codes" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/blocks.sqlite", .{root}, 0);
    defer allocator.free(path);
    const backup_path = try std.fmt.allocPrint(allocator, "{s}/backup.sqlite", .{root});
    defer allocator.free(backup_path);
    try db.open(allocator, path);
    defer db.close();
    // IDs 1...4,196 span blocks 0...4 and stay above the SQ8 threshold
    // after the removals below.
    const files = SQ8_MIN_ROWS + 100;
    try db.insertSyntheticBenchmarkFiles(files);
    _ = try setSemanticModel("test/blocks-v1", 16);
    var rng = std.Random.DefaultPrng.init(99);
    var values: [16]f32 = undefined;
    for (0..files) |i| {
        for (&values) |*value| value.* = rng.random().float(f32) * 2 - 1;
        try vector.normalize(&values);
        try upsertSemanticEmbedding(allocator, @intCast(i + 1), @intCast(i + 1), &values);
    }
    const query = values;
    const Check = struct {
        fn packedMatchesExact(gpa: std.mem.Allocator, q: []const f32, expect_packed: bool) ![]vector.Match {
            const exact = (try streamActiveVectorTopKWithMode(gpa, q, .{}, 20, .exact)).?;
            defer gpa.free(exact.matches);
            const compact = (try streamActiveVectorTopK(gpa, q, .{}, 20)).?;
            errdefer gpa.free(compact.matches);
            try std.testing.expect(compact.quantized);
            try std.testing.expectEqual(expect_packed, compact.packed_blocks);
            try std.testing.expectEqual(exact.matches.len, compact.matches.len);
            for (exact.matches, compact.matches) |a, b| {
                try std.testing.expectEqual(a.file_id, b.file_id);
                try std.testing.expectEqual(a.score, b.score);
                try std.testing.expectEqual(a.source_content_hash, b.source_content_hash);
            }
            return compact.matches;
        }
        fn contains(matches: []const vector.Match, id: i32) bool {
            for (matches) |match| if (match.file_id == id) return true;
            return false;
        }
    };
    // Unpacked codes use the row scan; packing switches to blocks.
    allocator.free(try Check.packedMatchesExact(allocator, &query, false));
    try std.testing.expectEqual(@as(usize, 5), try packSemanticBlocks());
    try std.testing.expectEqual(@as(usize, 0), try packSemanticBlocks());
    allocator.free(try Check.packedMatchesExact(allocator, &query, true));

    // Cancellation interrupts the block scan and leaves the reader reusable.
    const Cancel = struct {
        fn duringScan(_: ?*anyopaque) callconv(.c) c_int {
            query_cancel.current.?.cancel();
            return 1;
        }
    };
    const reader = try semanticReaderLocked(path, (try activeSemanticInfo()).?.connection_serial);
    var request: query_cancel.Request = .{};
    query_cancel.current = &request;
    c.sqlite3_progress_handler(reader, 50, Cancel.duringScan, null);
    try std.testing.expectError(error.Cancelled, streamActiveVectorTopK(allocator, &query, .{}, 20));
    query_cancel.current = null;
    c.sqlite3_progress_handler(reader, 1000, db.queryProgress, null);
    try std.testing.expect(c.sqlite3_get_autocommit(reader) != 0);
    try std.testing.expect(c.sqlite3_next_stmt(reader, null) == null);
    allocator.free(try Check.packedMatchesExact(allocator, &query, true));

    // A changed embedding dirties its block; the row scan serves it at once.
    var near = query;
    near[0] += 0.001;
    try vector.normalize(&near);
    try upsertSemanticEmbedding(allocator, 10, 10, &near);
    const updated = try Check.packedMatchesExact(allocator, &near, true);
    defer allocator.free(updated);
    try std.testing.expectEqual(@as(i32, 10), updated[0].file_id);

    // A source change invalidates the embedding and queues the file again,
    // which defers packing its block only.
    try db.execLocked("UPDATE files SET content_hash=-1 WHERE id=10;");
    try std.testing.expectEqual(@as(usize, 0), try packSemanticBlocks());
    const changed = try Check.packedMatchesExact(allocator, &near, true);
    defer allocator.free(changed);
    try std.testing.expect(!Check.contains(changed, 10));
    try upsertSemanticEmbedding(allocator, 2000, 2000, &near);
    try std.testing.expectEqual(@as(usize, 1), try packSemanticBlocks());
    {
        // Only the block holding the re-queued file stays dirty.
        const dirty = try db.prepareOn(try db.handleLocked(), "SELECT group_concat(block_no) FROM semantic_sq8_dirty");
        defer _ = c.sqlite3_finalize(dirty);
        try std.testing.expectEqual(c.SQLITE_ROW, c.sqlite3_step(dirty));
        try std.testing.expectEqualStrings("0", columnBytes(dirty, 0));
    }
    allocator.free(try Check.packedMatchesExact(allocator, &near, true));
    try db.execLocked("DELETE FROM files WHERE id IN (10,4096);");
    try std.testing.expectEqual(@as(usize, 2), try packSemanticBlocks());
    const removed = try Check.packedMatchesExact(allocator, &query, true);
    defer allocator.free(removed);
    try std.testing.expect(!Check.contains(removed, 4096));

    // Restored blocks are rebuilt from canonical rows, never trusted.
    try db.execLocked("UPDATE semantic_sq8_blocks SET codes=zeroblob(length(codes)) WHERE block_no=0;");
    try db.backup.backupTo(backup_path);
    try db.backup.restoreFrom(backup_path);
    try std.testing.expect(try packSemanticBlocks() > 0);
    allocator.free(try Check.packedMatchesExact(allocator, &query, true));

    // Broad SQL-filtered queries (duration admitting >= SQ8_MIN_ROWS) also use
    // packed SQ8 blocks and match filtered Float32 exact retrieval on IDs, order, and scores.
    const broad_filter = vector.Filter{ .min_duration_ms = 105 };
    const filtered_exact = (try streamActiveVectorTopKWithMode(allocator, &query, broad_filter, 20, .exact)).?;
    defer allocator.free(filtered_exact.matches);
    const filtered_packed = (try streamActiveVectorTopKWithMode(allocator, &query, broad_filter, 20, .auto)).?;
    defer allocator.free(filtered_packed.matches);
    try std.testing.expect(filtered_packed.packed_blocks);
    try std.testing.expectEqual(filtered_exact.matches.len, filtered_packed.matches.len);
    for (filtered_exact.matches, filtered_packed.matches) |a, b| {
        try std.testing.expectEqual(a.file_id, b.file_id);
        try std.testing.expectApproxEqAbs(a.score, b.score, 1.0e-6);
    }

    // Schema-18 catalogs gain blocks and are packed when opened.
    try db.execLocked(semantic_blocks.dropForTests ++ "PRAGMA user_version=18;");
    db.close();
    try db.open(allocator, path);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    allocator.free(try Check.packedMatchesExact(allocator, &query, true));
}
