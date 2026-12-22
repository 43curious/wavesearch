const std = @import("std");
const builtin = @import("builtin");
const vector = @import("vector.zig");
const fingerprint = @import("fingerprint.zig");
const sync = @import("sync.zig");
const query_cancel = @import("query.zig");
const text_mod = @import("text.zig");
// Only the proven move's source UPDATE may bypass mtime-based invalidation.
// The thread-local scope cannot affect concurrent writers or another file.
pub threadlocal var verified_move_id: i64 = 0;

// SQLite invokes progress on the executing thread. TLS selects only that
// request; never sqlite3_interrupt the shared connection from a canceller.
pub fn queryProgress(_: ?*anyopaque) callconv(.c) c_int {
    return if (query_cancel.isCancelled()) 1 else 0;
}

pub const c = @import("c");
// Domain modules. They share this file's connection, locks and statement
// helpers, which are public for them alone: other files use catalog functions.
pub const waveforms = @import("catalog_waveforms.zig");
pub const embeddings = @import("catalog_embeddings.zig");
pub const fingerprints = @import("catalog_fingerprints.zig");
pub const backup = @import("catalog_backup.zig");
pub const migrations = @import("db_migrations.zig");
pub const index_stage = @import("index_stage.zig");
pub const migrateLocked = migrations.migrateLocked;
pub const validateRestoreSchema = migrations.validateRestoreSchema;
pub const IndexStage = index_stage.IndexStage;
pub const applyFolderIndex = index_stage.applyFolderIndex;
pub const applyFolderIndexCancellable = index_stage.applyFolderIndexCancellable;
pub extern fn ws_sqlite_transient() c.sqlite3_destructor_type;

pub const SCHEMA_VERSION: i32 = 21;
pub const Testing = if (builtin.is_test) struct {
    pub threadlocal var before_fingerprint_repack_publish: ?*const fn () void = null;
} else struct {};
const file_identity = @import("file_identity.zig");
const selects = @import("selects.zig");
const ucs = @import("ucs.zig");
const Technical = @import("wav_metadata.zig").Technical;
pub const PAGE_SIZE: usize = 16384;
pub const CACHE_KIB: usize = 8192;
pub const QUANTIZED_BACKFILL_SQL = "INSERT OR REPLACE INTO semantic_sq8 SELECT model_id,file_id,source_content_hash,ws_sq8_v1(vector) FROM file_embeddings;";
pub const QUANTIZED_INDEX_SQL =
    "CREATE TABLE IF NOT EXISTS semantic_sq8(" ++
    "model_id INTEGER NOT NULL,file_id INTEGER NOT NULL,source_content_hash INTEGER NOT NULL,code BLOB NOT NULL," ++
    "PRIMARY KEY(model_id,file_id),FOREIGN KEY(model_id,file_id) REFERENCES file_embeddings(model_id,file_id) ON DELETE CASCADE ON UPDATE CASCADE) WITHOUT ROWID;" ++
    QUANTIZED_BACKFILL_SQL ++
    "CREATE TRIGGER IF NOT EXISTS file_embeddings_sq8_ai AFTER INSERT ON file_embeddings BEGIN " ++
    "INSERT INTO semantic_sq8 VALUES(new.model_id,new.file_id,new.source_content_hash,ws_sq8_v1(new.vector)); END;" ++
    "CREATE TRIGGER IF NOT EXISTS file_embeddings_sq8_au AFTER UPDATE OF vector,source_content_hash ON file_embeddings BEGIN " ++
    "UPDATE semantic_sq8 SET source_content_hash=new.source_content_hash,code=ws_sq8_v1(new.vector) WHERE model_id=new.model_id AND file_id=new.file_id; END;";
pub const DROP_QUANTIZED_INDEX_SQL = "DROP TRIGGER file_embeddings_sq8_ai; DROP TRIGGER file_embeddings_sq8_au; DROP TABLE semantic_sq8;";

/// SQLite owns index maintenance, rollback, and backup consistency. No separate
/// ANN graph or cache can become stale after an embedding update.
pub fn registerVectorFunctions(handle: *c.sqlite3) !void {
    const Moves = struct {
        fn verified(context: ?*c.sqlite3_context, _: c_int, args: [*c]?*c.sqlite3_value) callconv(.c) void {
            c.sqlite3_result_int(context, @intFromBool(verified_move_id != 0 and verified_move_id == c.sqlite3_value_int64(args[0])));
        }
    };
    if (c.sqlite3_create_function_v2(handle, "ws_verified_move_v1", 1, c.SQLITE_UTF8 | c.SQLITE_INNOCUOUS, null, Moves.verified, null, null, null) != c.SQLITE_OK) return error.FunctionRegistrationFailed;
    const Callback = struct {
        fn quantize(context: ?*c.sqlite3_context, _: c_int, args: [*c]?*c.sqlite3_value) callconv(.c) void {
            const raw = c.sqlite3_value_blob(args[0]);
            const length: usize = @intCast(c.sqlite3_value_bytes(args[0]));
            if (raw == null or length == 0 or length % 4 != 0 or length / 4 > vector.MAX_DIMENSION) {
                c.sqlite3_result_error(context, "InvalidVectorBlob", -1);
                return;
            }
            const allocator = std.heap.c_allocator;
            const values = allocator.alloc(f32, length / 4) catch {
                c.sqlite3_result_error_nomem(context);
                return;
            };
            defer allocator.free(values);
            vector.decodeNormalizedInto(@as([*]const u8, @ptrCast(raw))[0..length], values) catch {
                c.sqlite3_result_error(context, "InvalidStoredVector", -1);
                return;
            };
            const bytes = vector.quantize(allocator, values) catch {
                c.sqlite3_result_error_nomem(context);
                return;
            };
            defer allocator.free(bytes);
            c.sqlite3_result_blob(context, bytes.ptr, @intCast(bytes.len), ws_sqlite_transient());
        }
    };
    if (c.sqlite3_create_function_v2(handle, "ws_sq8_v1", 1, c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC | c.SQLITE_INNOCUOUS, null, Callback.quantize, null, null, null) != c.SQLITE_OK) return error.FunctionRegistrationFailed;
    const Names = struct {
        fn key(context: ?*c.sqlite3_context, _: c_int, args: [*c]?*c.sqlite3_value) callconv(.c) void {
            const ptr = c.sqlite3_value_text(args[0]) orelse {
                c.sqlite3_result_null(context);
                return;
            };
            const input = ptr[0..@intCast(c.sqlite3_value_bytes(args[0]))];
            const result = text_mod.normalize(if (c.sqlite3_user_data(context) != null) std.fs.path.stem(input) else input);
            c.sqlite3_result_text(context, result.buf[0..].ptr, @intCast(result.len), ws_sqlite_transient());
        }
    };
    const flags = c.SQLITE_UTF8 | c.SQLITE_DETERMINISTIC | c.SQLITE_INNOCUOUS;
    if (c.sqlite3_create_function_v2(handle, "ws_name_key", 1, flags, null, Names.key, null, null, null) != c.SQLITE_OK or
        c.sqlite3_create_function_v2(handle, "ws_stem_key", 1, flags, @ptrFromInt(1), Names.key, null, null, null) != c.SQLITE_OK) return error.FunctionRegistrationFailed;
}
pub const MODEL_KEY_CAPACITY = 128;
pub var db_handle: ?*c.sqlite3 = null;
pub var db_path_owned: ?[:0]u8 = null;
pub var mutex: sync.Mutex = .{};
// Index connections never hold the metadata mutex during a manifest copy or
// publication. Close/reopen waits for those connections before replacing files.
pub var index_connection_mutex: sync.Mutex = .{};
var lexical_reader: ?*c.sqlite3 = null;
var lexical_reader_serial: u64 = 0;
var lexical_reader_mutex: sync.Mutex = .{};
pub var connection_serial: u64 = 0;
pub var pending_query_steps: [2]u64 = .{ 0, 0 };

/// Fixed-slot prepared-statement cache for hot invariant queries on the main
/// connection (guarded by `db.mutex`, finalized before close/reopen).
pub const HotStmt = enum {
    catalog_revision,
    has_pending_embeddings,
    is_file_pending_for_model,
    acoustic_groups_dirty,
    acoustic_group_info,
    fingerprint_status,
    waveform_work_pending,
    lookup_file_by_id,
    lookup_file_by_path,
    file_path_by_id,
    file_category_by_id,
    file_metadata_by_id,
    file_identity_by_id,
    waveform_tier_size_detailed,
    waveform_tier_size_universal,
    waveform_tier_load_detailed,
    waveform_tier_load_universal,
    waveform_tier_touch_detailed,
    waveform_cache_status,
};

var main_stmt_cache: [std.enums.values(HotStmt).len]?*c.sqlite3_stmt = @splat(null);

pub fn cachedStmtLocked(slot: HotStmt, comptime sql: [:0]const u8) !*c.sqlite3_stmt {
    const idx = @backingInt(slot);
    if (main_stmt_cache[idx]) |stmt| return stmt;
    const stmt = try prepareLocked(sql);
    main_stmt_cache[idx] = stmt;
    return stmt;
}

pub fn releaseCachedStmt(stmt: *c.sqlite3_stmt) void {
    _ = c.sqlite3_reset(stmt);
    _ = c.sqlite3_clear_bindings(stmt);
}

pub fn clearMainStmtCacheLocked() void {
    for (&main_stmt_cache) |*slot| {
        if (slot.*) |stmt| {
            _ = c.sqlite3_finalize(stmt);
            slot.* = null;
        }
    }
}

pub fn pendingQueryStepsForTests() [2]u64 {
    lock();
    defer mutex.unlock();
    return pending_query_steps;
}
pub fn catalogRevision() ![2]u64 {
    lock();
    defer mutex.unlock();
    return catalogRevisionLocked();
}

fn catalogRevisionLocked() ![2]u64 {
    const stmt = try cachedStmtLocked(.catalog_revision, "SELECT generation FROM catalog_stats WHERE singleton=1");
    defer releaseCachedStmt(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return .{ connection_serial, @intCast(c.sqlite3_column_int64(stmt, 0)) };
}

pub fn catalogRevisionOn(handle: *c.sqlite3, serial: u64) ![2]u64 {
    const stmt = try prepareOn(handle, "SELECT generation FROM catalog_stats WHERE singleton=1");
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return .{ serial, @intCast(c.sqlite3_column_int64(stmt, 0)) };
}

pub fn wallClockNs() i64 {
    var timestamp: c.struct_timespec = undefined;
    if (c.timespec_get(&timestamp, c.TIME_UTC) == c.TIME_UTC) {
        return @as(i64, @intCast(timestamp.tv_sec)) * std.time.ns_per_s + @as(i64, @intCast(timestamp.tv_nsec));
    }
    return @as(i64, @intCast(c.time(null))) * std.time.ns_per_s;
}

pub fn lock() void {
    mutex.lock();
}

pub const ScannedFile = struct {
    path: []const u8,
    relative_path: []const u8,
    name: []const u8,
    search_text: []const u8,
    duration_ms: i32,
    content_hash: i64,
    file_size: i64,
    mtime_ns: i64,
    identity_kind: file_identity.Kind = .unknown,
    hash_algorithm: file_identity.Algorithm = .unknown,
    sha256: ?[32]u8 = null,
    description: []const u8 = "",
    metadata: ?Technical = null,
    ucs_id: ?u32 = null,
};

pub const Candidate = @import("types.zig").SearchCandidate;

pub const FileInfo = struct {
    id: i64,
    file_size: i64,
    mtime_ns: i64,
    content_hash: i64,
    has_waveform: bool,
    identity_kind: file_identity.Kind,
    hash_algorithm: file_identity.Algorithm,
};

pub const ExistingFile = struct {
    relative_path: []u8,
    file_size: i64,
    mtime_ns: i64,
    content_hash: i64,
};

pub fn freeFolderManifest(allocator: std.mem.Allocator, manifest: []ExistingFile) void {
    for (manifest) |file| allocator.free(file.relative_path);
    allocator.free(manifest);
}

pub fn open(_: std.mem.Allocator, path: []const u8) !void {
    index_connection_mutex.lock();
    defer index_connection_mutex.unlock();
    lock();
    defer mutex.unlock();
    closeLocked();

    const path_z = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.c_allocator.free(path_z);

    var handle: ?*c.sqlite3 = null;
    // Only this shared connection keeps SQLite's own mutex as a backstop: it
    // is reached through `lock()` from many modules. Every other connection is
    // owned by one call or serialized by its own Zig mutex and opens NOMUTEX.
    const flags = c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_FULLMUTEX;
    if (c.sqlite3_open_v2(path_z.ptr, &handle, flags, null) != c.SQLITE_OK) {
        if (handle) |h| _ = c.sqlite3_close_v2(h);
        return error.DbOpenFailed;
    }
    db_handle = handle;
    c.sqlite3_progress_handler(handle, 1000, queryProgress, null);
    db_path_owned = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
    const next_serial = connection_serial +% 1;
    @atomicStore(u64, &connection_serial, if (next_serial == 0) 1 else next_serial, .release);
    errdefer closeLocked();
    try registerVectorFunctions(handle.?);

    if (c.sqlite3_busy_timeout(handle, 5000) != c.SQLITE_OK) return error.PragmaFailed;
    // Existing WAL catalogs are never vacuumed on startup. compactTo creates
    // an explicit checked copy; new catalogs get blob-friendly pages directly.
    try execLocked("PRAGMA page_size=16384;");
    try applyPragmasLocked();
    try migrateLocked();
    // Migrated or interrupted packing leaves dirty blocks, which stay correct
    // through row scans. Opening must not fail because packing did.
    _ = embeddings.packSemanticBlocksLocked() catch 0;
}

pub fn close() void {
    index_connection_mutex.lock();
    defer index_connection_mutex.unlock();
    lock();
    defer mutex.unlock();
    closeLocked();
}

fn closeLexicalReader() void {
    lexical_reader_mutex.lock();
    defer lexical_reader_mutex.unlock();
    if (lexical_reader) |reader| {
        _ = c.sqlite3_close_v2(reader);
        lexical_reader = null;
        lexical_reader_serial = 0;
    }
}

pub const LexicalReader = struct {
    handle: *c.sqlite3,
    uses_main_lock: bool,

    pub fn acquire() !LexicalReader {
        // Fast path: reuse an already-open read-only WAL connection without
        // touching db.mutex, so lexical searches never wait behind background writes.
        lexical_reader_mutex.lock();
        if (lexical_reader) |reader| {
            if (lexical_reader_serial == @atomicLoad(u64, &connection_serial, .acquire)) {
                return .{ .handle = reader, .uses_main_lock = false };
            }
            _ = c.sqlite3_close_v2(reader);
            lexical_reader = null;
            lexical_reader_serial = 0;
        }
        lexical_reader_mutex.unlock();

        const snapshot = blk: {
            lock();
            const h = db_handle orelse {
                mutex.unlock();
                return error.NotOpen;
            };
            const path = db_path_owned orelse {
                mutex.unlock();
                return error.NotOpen;
            };
            if (path.len == 0 or std.mem.eql(u8, path, ":memory:")) {
                // Keep db.mutex held for in-memory catalogs that cannot be opened by path.
                return .{ .handle = h, .uses_main_lock = true };
            }
            const copy = std.heap.c_allocator.dupeSentinel(u8, path, 0) catch |err| {
                mutex.unlock();
                return err;
            };
            const serial = connection_serial;
            mutex.unlock();
            break :blk .{ .path = copy, .serial = serial };
        };
        defer std.heap.c_allocator.free(snapshot.path);

        lexical_reader_mutex.lock();
        errdefer lexical_reader_mutex.unlock();
        if (lexical_reader) |reader| {
            if (lexical_reader_serial == snapshot.serial) return .{ .handle = reader, .uses_main_lock = false };
            _ = c.sqlite3_close_v2(reader);
            lexical_reader = null;
            lexical_reader_serial = 0;
        }
        var opened: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(snapshot.path.ptr, &opened, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
            if (opened) |h| _ = c.sqlite3_close_v2(h);
            return error.DbOpenFailed;
        }
        const reader = opened orelse return error.DbOpenFailed;
        errdefer {
            _ = c.sqlite3_close_v2(reader);
            lexical_reader = null;
            lexical_reader_serial = 0;
        }
        try registerVectorFunctions(reader);
        c.sqlite3_progress_handler(reader, 1000, queryProgress, null);
        if (c.sqlite3_busy_timeout(reader, 5000) != c.SQLITE_OK) return error.PragmaFailed;
        if (c.sqlite3_exec(reader, "PRAGMA query_only=ON; PRAGMA cache_size=-16384;", null, null, null) != c.SQLITE_OK) return error.PragmaFailed;
        lexical_reader = reader;
        lexical_reader_serial = snapshot.serial;
        return .{ .handle = reader, .uses_main_lock = false };
    }

    pub fn release(self: LexicalReader) void {
        if (self.uses_main_lock) {
            mutex.unlock();
        } else {
            lexical_reader_mutex.unlock();
        }
    }
};

fn closeLocked() void {
    clearMainStmtCacheLocked();
    closeLexicalReader();
    embeddings.closeSemanticReader();
    if (db_handle) |h| {
        _ = c.sqlite3_close_v2(h);
        db_handle = null;
    }
    if (db_path_owned) |owned| {
        std.heap.c_allocator.free(owned);
        db_path_owned = null;
    }
}

pub fn handleLocked() !*c.sqlite3 {
    return db_handle orelse error.NotOpen;
}

pub fn execLocked(sql: [*:0]const u8) !void {
    return execOn(try handleLocked(), sql);
}

pub fn execOn(handle: *c.sqlite3, sql: [*:0]const u8) !void {
    if (c.sqlite3_exec(handle, sql, null, null, null) != c.SQLITE_OK) return error.ExecFailed;
}

pub fn applyPragmasLocked() !void {
    // journal_mode returns a row, so verify that WAL was actually selected.
    var stmt: ?*c.sqlite3_stmt = null;
    const h = try handleLocked();
    if (c.sqlite3_prepare_v2(h, "PRAGMA journal_mode=WAL", -1, &stmt, null) != c.SQLITE_OK) return error.PragmaFailed;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.PragmaFailed;
    const mode = c.sqlite3_column_text(stmt, 0) orelse return error.PragmaFailed;
    const mode_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
    if (!std.ascii.eqlIgnoreCase(mode[0..mode_len], "wal")) return error.PragmaFailed;

    try execLocked("PRAGMA synchronous=NORMAL;");
    try execLocked("PRAGMA foreign_keys=ON;");
    try execLocked("PRAGMA cache_size=-8192;");
    try execLocked("PRAGMA temp_store=MEMORY;");
    try execLocked("PRAGMA temp.cache_size=-2048;");
}

pub fn userVersionLocked() !i32 {
    var stmt: ?*c.sqlite3_stmt = null;
    const h = try handleLocked();
    if (c.sqlite3_prepare_v2(h, "PRAGMA user_version", -1, &stmt, null) != c.SQLITE_OK) return error.PrepareFailed;
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(stmt, 0);
}

pub fn prepareLocked(sql: [*:0]const u8) !*c.sqlite3_stmt {
    return prepareOn(try handleLocked(), sql);
}

pub fn prepareOn(handle: *c.sqlite3, sql: [*:0]const u8) !*c.sqlite3_stmt {
    var stmt: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, sql, -1, &stmt, null) != c.SQLITE_OK) {
        try query_cancel.check();
        return error.PrepareFailed;
    }
    return stmt orelse error.PrepareFailed;
}

pub fn bindText(stmt: *c.sqlite3_stmt, index: c_int, value: []const u8) !void {
    if (c.sqlite3_bind_text(stmt, index, value.ptr, @intCast(value.len), ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
}

pub fn bindInt(stmt: *c.sqlite3_stmt, index: c_int, value: i32) !void {
    if (c.sqlite3_bind_int(stmt, index, value) != c.SQLITE_OK) return error.BindFailed;
}

pub fn bindOptionalInt(stmt: *c.sqlite3_stmt, index: c_int, value: ?i32) !void {
    if (value) |number| return bindInt(stmt, index, number);
    if (c.sqlite3_bind_null(stmt, index) != c.SQLITE_OK) return error.BindFailed;
}

pub fn bindInt64(stmt: *c.sqlite3_stmt, index: c_int, value: i64) !void {
    if (c.sqlite3_bind_int64(stmt, index, value) != c.SQLITE_OK) return error.BindFailed;
}

pub fn bindOptionalDigest(stmt: *c.sqlite3_stmt, index: c_int, digest: ?[32]u8) !void {
    const rc = if (digest) |value| c.sqlite3_bind_blob(stmt, index, &value, value.len, ws_sqlite_transient()) else c.sqlite3_bind_null(stmt, index);
    if (rc != c.SQLITE_OK) return error.BindFailed;
}

pub fn columnTechnical(stmt: *c.sqlite3_stmt, first: c_int) ?Technical {
    if (c.sqlite3_column_type(stmt, first + 4) == c.SQLITE_NULL) return null;
    var values: [4]?u32 = undefined;
    for (&values, 0..) |*value, i| {
        const index = first + @as(c_int, @intCast(i));
        value.* = if (c.sqlite3_column_type(stmt, index) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int64(stmt, index));
    }
    return .{ .channels = values[0], .sample_rate = values[1], .bit_depth = values[2], .encoding = values[3], .limited = c.sqlite3_column_int(stmt, first + 4) != 0 };
}

pub fn columnDigest(stmt: *c.sqlite3_stmt, index: c_int) ?[32]u8 {
    const ptr = c.sqlite3_column_blob(stmt, index) orelse return null;
    if (c.sqlite3_column_bytes(stmt, index) != 32) return null;
    return @as(*const [32]u8, @ptrCast(ptr)).*;
}

fn saveMoveDigestOn(handle: *c.sqlite3, file_id: i64, digest: [32]u8) !void {
    const stmt = try prepareOn(handle, "INSERT INTO file_move_identities(file_id,sha256) VALUES(?,?) ON CONFLICT(file_id) DO UPDATE SET sha256=excluded.sha256");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt64(stmt, 1, file_id);
    try bindOptionalDigest(stmt, 2, digest);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
}

pub fn columnSlice(stmt: *c.sqlite3_stmt, column: c_int) []const u8 {
    const ptr = c.sqlite3_column_text(stmt, column) orelse return "";
    return ptr[0..@intCast(c.sqlite3_column_bytes(stmt, column))];
}

/// Named-parameter SQL filter clauses (`:ch`, `:sr`, `:bits`, `:fmt`, `:tags`,
/// `:tag_count`) shared across lexical, exact-name, duration, and semantic queries.
pub fn extraFilterClauses(comptime prefix: []const u8, filter: vector.Filter) [3][]const u8 {
    return .{
        if (filter.hasAudioMeta()) " AND EXISTS(SELECT 1 FROM file_audio_metadata m WHERE m.file_id=" ++ prefix ++ "id AND (:ch IS NULL OR m.channels=:ch) AND (:sr IS NULL OR m.sample_rate=:sr) AND (:bits IS NULL OR m.bit_depth=:bits))" else "",
        if (filter.format_ext != null) " AND lower(substr(" ++ prefix ++ "name,-length(:fmt)))=:fmt" else "",
        if (filter.tags != null) " AND " ++ prefix ++ "id IN (SELECT s.file_id FROM user_tags t JOIN user_sources s ON s.id=t.source_id WHERE s.file_id IS NOT NULL AND instr(:tags,char(31)||lower(t.name)||char(31))>0 GROUP BY s.file_id HAVING COUNT(DISTINCT lower(t.name))=:tag_count)" else "",
    };
}

fn bindNamedInt(stmt: *c.sqlite3_stmt, name: [*:0]const u8, value: i32) !void {
    const idx = c.sqlite3_bind_parameter_index(stmt, name);
    if (idx != 0) try bindInt(stmt, idx, value);
}

fn bindNamedOptionalInt(stmt: *c.sqlite3_stmt, name: [*:0]const u8, value: ?i32) !void {
    const idx = c.sqlite3_bind_parameter_index(stmt, name);
    if (idx != 0) try bindOptionalInt(stmt, idx, value);
}

fn bindNamedText(stmt: *c.sqlite3_stmt, name: [*:0]const u8, value: []const u8) !void {
    const idx = c.sqlite3_bind_parameter_index(stmt, name);
    if (idx != 0) try bindText(stmt, idx, value);
}

/// Binds every named parameter from `filter` that appears in `stmt`.
pub fn bindFilterNamed(stmt: *c.sqlite3_stmt, filter: vector.Filter) !void {
    try bindNamedOptionalInt(stmt, ":folder", filter.folder_id);
    try bindNamedInt(stmt, ":folder_neg", filter.folder_id orelse -1);
    try bindNamedInt(stmt, ":min_dur", filter.min_duration_ms);
    try bindNamedInt(stmt, ":max_dur", filter.max_duration_ms);
    try bindNamedInt(stmt, ":max_dur_inf", if (filter.max_duration_ms == 0) std.math.maxInt(i32) else filter.max_duration_ms);
    try bindNamedOptionalInt(stmt, ":cat", if (filter.category) |v| @intCast(v) else null);
    if (filter.hasAudioMeta()) {
        try bindNamedOptionalInt(stmt, ":ch", if (filter.channels) |v| @intCast(v) else null);
        try bindNamedOptionalInt(stmt, ":sr", if (filter.sample_rate) |v| @intCast(v) else null);
        try bindNamedOptionalInt(stmt, ":bits", if (filter.bit_depth) |v| @intCast(v) else null);
    }
    if (filter.format_ext) |ext| try bindNamedText(stmt, ":fmt", ext);
    if (filter.tags) |tags| {
        try bindNamedText(stmt, ":tags", tags);
        try bindNamedInt(stmt, ":tag_count", @intCast(filter.tag_count));
    }
}

pub fn unicodeCandidates(allocator: std.mem.Allocator, query: []const u8, filter: vector.Filter, limit: usize) ![]Candidate {
    return ftsCandidates(allocator, "files_fts", query, filter, limit);
}

pub fn trigramCandidates(allocator: std.mem.Allocator, query: []const u8, filter: vector.Filter, limit: usize) ![]Candidate {
    return ftsCandidates(allocator, "files_trigram", query, filter, limit);
}

const LexicalHit = struct {
    file_id: i32,
    rank: f64,
    fn less(_: void, a: LexicalHit, b: LexicalHit) bool {
        return if (a.rank == b.rank) a.file_id < b.file_id else a.rank < b.rank;
    }
};

fn ftsCandidates(allocator: std.mem.Allocator, comptime table: []const u8, query: []const u8, filter: vector.Filter, limit: usize) ![]Candidate {
    if (limit == 0) return allocator.alloc(Candidate, 0);
    const reader = try LexicalReader.acquire();
    defer reader.release();
    const has_sql_filter = filter.hasSqlFilter();
    const has_text_filter = !filter.text.isEmpty();
    const extra = extraFilterClauses("", filter);
    var filter_buf: [1024]u8 = undefined;
    const predicate = if (has_sql_filter)
        try std.fmt.bufPrint(&filter_buf, " AND rowid IN (SELECT id FROM files WHERE (:folder IS NULL OR folder_id=:folder) AND duration_ms>=:min_dur AND (:max_dur=0 OR duration_ms<=:max_dur) AND (:cat IS NULL OR ucs_id=:cat){s}{s}{s})", .{ extra[0], extra[1], extra[2] })
    else
        "";
    var sql_buf: [1536]u8 = undefined;
    const trigram = comptime std.mem.eql(u8, table, "files_trigram");
    const use_sql_limit = trigram and !has_text_filter;
    const order = if (use_sql_limit) " ORDER BY rank,rowid LIMIT :lim" else if (trigram) " ORDER BY rank,rowid" else " ORDER BY rank";
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT rowid,rank FROM {s} WHERE {s} MATCH :q{s}{s}", .{ table, table, predicate, order }, 0);
    const stmt = try prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindNamedText(stmt, ":q", query);
    if (has_sql_filter) try bindFilterNamed(stmt, filter);
    if (use_sql_limit) try bindNamedInt(stmt, ":lim", @intCast(@min(limit, @as(usize, std.math.maxInt(i32)))));
    const text_check: ?*c.sqlite3_stmt = if (has_text_filter)
        try prepareOn(reader.handle, "SELECT name,path,search_text FROM files WHERE id=?")
    else
        null;
    defer if (text_check) |s| {
        _ = c.sqlite3_finalize(s);
    };
    var hits: std.ArrayList(LexicalHit) = .empty;
    defer hits.deinit(allocator);
    try hits.ensureTotalCapacity(allocator, limit);
    var worst: usize = 0;
    while (true) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const id = c.sqlite3_column_int64(stmt, 0);
        if (id < 0 or id > std.math.maxInt(i32)) return error.ResultIdOverflow;
        const hit = LexicalHit{ .file_id = @intCast(id), .rank = c.sqlite3_column_double(stmt, 1) };
        if (hits.items.len == limit and hit.rank > hits.items[worst].rank) break;
        if (text_check) |check_stmt| {
            _ = c.sqlite3_reset(check_stmt);
            _ = c.sqlite3_clear_bindings(check_stmt);
            try bindInt(check_stmt, 1, hit.file_id);
            if (c.sqlite3_step(check_stmt) != c.SQLITE_ROW) continue;
            if (!filter.text.matches(columnTextSlice(check_stmt, 0), columnTextSlice(check_stmt, 1), columnTextSlice(check_stmt, 2))) continue;
        }
        if (hits.items.len < limit) {
            hits.appendAssumeCapacity(hit);
            if (LexicalHit.less({}, hits.items[worst], hit)) worst = hits.items.len - 1;
        } else if (LexicalHit.less({}, hit, hits.items[worst])) {
            hits.items[worst] = hit;
            for (hits.items, 0..) |item, i| if (LexicalHit.less({}, hits.items[worst], item)) {
                worst = i;
            };
        }
        // Consume the ENTIRE cutoff tie, retaining the smallest IDs. Native
        // FTS rank ordering avoids a temp sort without nondeterministic cutoffs.
    }
    if (hits.items.len == 0) return allocator.alloc(Candidate, 0);
    std.mem.sort(LexicalHit, hits.items, {}, LexicalHit.less);
    return hydrateLexicalHits(allocator, reader.handle, hits.items);
}

fn hydrateLexicalHits(allocator: std.mem.Allocator, handle: *c.sqlite3, hits: []const LexicalHit) ![]Candidate {
    const CHUNK = 64;
    var rows: std.ArrayList(Candidate) = .empty;
    errdefer rows.deinit(allocator);
    try rows.ensureTotalCapacity(allocator, hits.len);

    // A chunk of rows exceeds 200 KiB, too large for small host worker stacks.
    const chunk_rows = try allocator.alloc(Candidate, @min(CHUNK, hits.len));
    defer allocator.free(chunk_rows);
    var chunk_present: [CHUNK]bool = undefined;
    var offset: usize = 0;
    while (offset < hits.len) : (offset += CHUNK) {
        try query_cancel.check();
        const batch = hits[offset..@min(offset + CHUNK, hits.len)];
        @memset(chunk_present[0..batch.len], false);
        var query_buf: [512]u8 = undefined;
        var pos: usize = 0;
        const prefix = "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0.0 FROM files WHERE id IN (";
        @memcpy(query_buf[pos..][0..prefix.len], prefix);
        pos += prefix.len;
        for (0..batch.len) |i| {
            if (i > 0) {
                query_buf[pos] = ',';
                pos += 1;
            }
            query_buf[pos] = '?';
            pos += 1;
        }
        query_buf[pos] = ')';
        pos += 1;
        query_buf[pos] = 0;
        const hydrate = try prepareOn(handle, query_buf[0..pos :0]);
        defer _ = c.sqlite3_finalize(hydrate);
        for (batch, 0..) |hit, i| try bindInt(hydrate, @intCast(i + 1), hit.file_id);
        while (true) {
            try query_cancel.check();
            const rc = c.sqlite3_step(hydrate);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const row = try candidateAt(hydrate);
            for (batch, 0..) |hit, i| {
                if (hit.file_id == row.file_id) {
                    chunk_rows[i] = row;
                    chunk_rows[i].bm25 = hit.rank;
                    chunk_present[i] = true;
                    break;
                }
            }
        }
        for (0..batch.len) |i| {
            if (chunk_present[i]) rows.appendAssumeCapacity(chunk_rows[i]);
        }
    }
    return rows.toOwnedSlice(allocator);
}

pub fn exactNameCandidates(allocator: std.mem.Allocator, key: []const u8, filter: vector.Filter, limit: usize) ![]Candidate {
    const reader = try LexicalReader.acquire();
    defer reader.release();
    const has_text_filter = !filter.text.isEmpty();
    const extra = extraFilterClauses("f.", filter);
    const limit_clause = if (has_text_filter) "" else " LIMIT :lim";
    var sql_buf: [1280]u8 = undefined;
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT f.id,f.folder_id,f.path,f.name,f.duration_ms,f.content_hash,f.search_text,0.0 FROM files f NOT INDEXED WHERE f.id IN (SELECT file_id FROM file_search_keys WHERE name_key=:key UNION SELECT file_id FROM file_search_keys WHERE stem_key=:key) AND (:folder IS NULL OR f.folder_id=:folder) AND f.duration_ms>=:min_dur AND (:max_dur=0 OR f.duration_ms<=:max_dur) AND (:cat IS NULL OR f.ucs_id=:cat){s}{s}{s} ORDER BY f.id{s}", .{ extra[0], extra[1], extra[2], limit_clause }, 0);
    const stmt = try prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindNamedText(stmt, ":key", key);
    try bindFilterNamed(stmt, filter);
    if (!has_text_filter) try bindNamedInt(stmt, ":lim", @intCast(@min(limit, @as(usize, std.math.maxInt(i32)))));
    return collectFilteredCandidates(allocator, stmt, filter.text, limit);
}

// ponytail: rare short typos use at most 64 same-initial vocabulary terms;
// a dedicated edit-distance index is warranted only by real missed-query data.
pub fn shortTypoTerms(allocator: std.mem.Allocator, token: []const u8) ![][]u8 {
    var terms: std.ArrayList([]u8) = .empty;
    errdefer {
        for (terms.items) |term| allocator.free(term);
        terms.deinit(allocator);
    }
    const char_len = text_mod.utf8CharCount(token);
    const first_cp = text_mod.firstCodepoint(token) orelse return terms.toOwnedSlice(allocator);
    if (char_len < 2 or char_len > 24) return terms.toOwnedSlice(allocator);
    if (first_cp < 128 and !std.ascii.isAlphabetic(@intCast(first_cp))) return terms.toOwnedSlice(allocator);
    if (first_cp >= 0x10FFFF) return terms.toOwnedSlice(allocator);
    var lower_buf: [4]u8 = undefined;
    var upper_buf: [4]u8 = undefined;
    const lower_len = std.unicode.utf8Encode(first_cp, &lower_buf) catch return terms.toOwnedSlice(allocator);
    const upper_len = std.unicode.utf8Encode(first_cp + 1, &upper_buf) catch return terms.toOwnedSlice(allocator);
    const reader = try LexicalReader.acquire();
    defer reader.release();
    const stmt = try prepareOn(reader.handle, "SELECT term FROM files_vocab WHERE term>=? AND term<? AND length(term) BETWEEN ? AND ? ORDER BY doc DESC,term LIMIT 64");
    defer _ = c.sqlite3_finalize(stmt);
    try bindText(stmt, 1, lower_buf[0..lower_len]);
    try bindText(stmt, 2, upper_buf[0..upper_len]);
    try bindInt(stmt, 3, @intCast(char_len - 1));
    try bindInt(stmt, 4, @intCast(char_len + 1));
    while (true) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const ptr = c.sqlite3_column_text(stmt, 0) orelse continue;
        const term = ptr[0..@intCast(c.sqlite3_column_bytes(stmt, 0))];
        if (std.mem.eql(u8, term, token) or !text_mod.distanceAtMostOne(token, term)) continue;
        try terms.append(allocator, try allocator.dupe(u8, term));
    }
    return terms.toOwnedSlice(allocator);
}

pub fn durationCandidates(allocator: std.mem.Allocator, filter: vector.Filter, limit: usize) ![]Candidate {
    const reader = try LexicalReader.acquire();
    defer reader.release();
    const has_text_filter = !filter.text.isEmpty();
    const extra = extraFilterClauses("", filter);
    const limit_clause = if (has_text_filter) "" else " LIMIT :lim";
    var sql_buf: [1024]u8 = undefined;
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0.0 FROM files WHERE (:folder IS NULL OR folder_id=:folder) AND duration_ms>=:min_dur AND (:max_dur=0 OR duration_ms<=:max_dur) AND (:cat IS NULL OR ucs_id=:cat){s}{s}{s} ORDER BY name COLLATE NOCASE,id{s}", .{ extra[0], extra[1], extra[2], limit_clause }, 0);
    const stmt = try prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindFilterNamed(stmt, filter);
    if (!has_text_filter) try bindNamedInt(stmt, ":lim", @intCast(@min(limit, @as(usize, std.math.maxInt(i32)))));
    return collectFilteredCandidates(allocator, stmt, filter.text, limit);
}

pub fn listFolder(allocator: std.mem.Allocator, folder_id: i32, limit: usize) ![]Candidate {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked("SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0.0 FROM files WHERE folder_id=? ORDER BY name COLLATE NOCASE,id LIMIT ?");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, folder_id);
    try bindInt(stmt, 2, @intCast(@min(limit, @as(usize, std.math.maxInt(i32)))));
    return collectCandidates(allocator, stmt, limit);
}

pub fn listFolderPage(allocator: std.mem.Allocator, folder_id: i32, after_name: ?[]const u8, after_id: i32, limit: usize) ![]Candidate {
    lock();
    defer mutex.unlock();
    var sql_buf: [1024]u8 = undefined;
    // The C display name can truncate UTF-8. Resolve its complete sort key by ID.
    const cursor = if (after_name != null) " AND (name COLLATE NOCASE,id)>(COALESCE((SELECT name FROM files WHERE id=? AND folder_id=?),?) COLLATE NOCASE,?)" else "";
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0.0 FROM files WHERE folder_id=?{s} ORDER BY name COLLATE NOCASE,id LIMIT ?", .{cursor}, 0);
    const stmt = try prepareLocked(sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, folder_id);
    var parameter: c_int = 2;
    if (after_name) |name| {
        try bindInt(stmt, 2, after_id);
        try bindInt(stmt, 3, folder_id);
        try bindText(stmt, 4, name);
        try bindInt(stmt, 5, after_id);
        parameter = 6;
    }
    try bindInt(stmt, parameter, @intCast(limit));
    return collectCandidates(allocator, stmt, limit);
}

pub fn folderManifest(allocator: std.mem.Allocator, folder_id: i32) ![]ExistingFile {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked("SELECT relative_path,file_size,mtime_ns,content_hash FROM files WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, folder_id);

    var files: std.ArrayList(ExistingFile) = .empty;
    errdefer {
        for (files.items) |file| allocator.free(file.relative_path);
        files.deinit(allocator);
    }
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const ptr = c.sqlite3_column_text(stmt, 0) orelse return error.InvalidStoredPath;
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 0));
        try files.append(allocator, .{
            .relative_path = try allocator.dupe(u8, ptr[0..len]),
            .file_size = c.sqlite3_column_int64(stmt, 1),
            .mtime_ns = c.sqlite3_column_int64(stmt, 2),
            .content_hash = c.sqlite3_column_int64(stmt, 3),
        });
    }
    return files.toOwnedSlice(allocator);
}

fn collectCandidates(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, limit: usize) ![]Candidate {
    return collectFilteredCandidates(allocator, stmt, .{}, limit);
}

fn collectFilteredCandidates(allocator: std.mem.Allocator, stmt: *c.sqlite3_stmt, text_filter: vector.TextFilter, limit: usize) ![]Candidate {
    const check_text = !text_filter.isEmpty();
    var rows: std.ArrayList(Candidate) = .empty;
    errdefer rows.deinit(allocator);
    while (rows.items.len < limit) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        if (check_text and !text_filter.matches(columnTextSlice(stmt, 3), columnTextSlice(stmt, 2), columnTextSlice(stmt, 6))) continue;
        try rows.append(allocator, try candidateAt(stmt));
    }
    return rows.toOwnedSlice(allocator);
}

pub fn columnTextSlice(stmt: *c.sqlite3_stmt, column: c_int) []const u8 {
    const ptr = c.sqlite3_column_text(stmt, column) orelse return "";
    const len: usize = @intCast(c.sqlite3_column_bytes(stmt, column));
    return ptr[0..len];
}

fn candidateAt(stmt: *c.sqlite3_stmt) !Candidate {
    var row = Candidate{};
    const file_id = c.sqlite3_column_int64(stmt, 0);
    if (file_id < 0 or file_id > std.math.maxInt(c_int)) return error.ResultIdOverflow;
    row.file_id = @intCast(file_id);
    row.folder_id = c.sqlite3_column_int(stmt, 1);
    copyText(stmt, 2, &row.path);
    copyText(stmt, 3, &row.name);
    row.duration_ms = c.sqlite3_column_int(stmt, 4);
    row.content_hash = c.sqlite3_column_int64(stmt, 5);
    copyText(stmt, 6, &row.search_text);
    row.bm25 = c.sqlite3_column_double(stmt, 7);
    return row;
}

pub fn copyText(stmt: *c.sqlite3_stmt, column: c_int, dest: []u8) void {
    const ptr = c.sqlite3_column_text(stmt, column);
    if (ptr) |p| {
        const len = @min(@as(usize, @intCast(c.sqlite3_column_bytes(stmt, column))), dest.len - 1);
        @memcpy(dest[0..len], p[0..len]);
        dest[len] = 0;
    } else dest[0] = 0;
}

pub fn countForFolder(folder_id: i32) !c_int {
    return scalarCount("SELECT COUNT(*) FROM files WHERE folder_id=?", folder_id);
}

pub fn removeFolder(folder_id: i32) !void {
    lock();
    defer mutex.unlock();
    try execLocked("BEGIN IMMEDIATE;");
    errdefer execLocked("ROLLBACK;") catch {};
    const stmt = try prepareLocked("DELETE FROM files WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, folder_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.DeleteFailed;
    // files_ad maintains both FTS tables; foreign-key cascades remove semantic
    // vectors and terminal failures in the same transaction.
    try execLocked("COMMIT;");
}

pub fn duplicateCount(content_hash: i64) !c_int {
    if (content_hash <= 0) return 0;
    const group = blk: {
        lock();
        defer mutex.unlock();
        const revision = try catalogRevisionLocked();
        const stmt = try prepareLocked("SELECT id,identity_kind,hash_algorithm FROM files WHERE content_hash=? ORDER BY id");
        defer _ = c.sqlite3_finalize(stmt);
        try bindInt64(stmt, 1, content_hash);
        var count: u32 = 0;
        var first_id: i32 = 0;
        while (true) {
            try query_cancel.check();
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            if (c.sqlite3_column_int(stmt, 1) != @backingInt(file_identity.Kind.full) or c.sqlite3_column_int(stmt, 2) != @backingInt(file_identity.Algorithm.wyhash_size_le64_v1)) return 0;
            if (count == 0) first_id = c.sqlite3_column_int(stmt, 0);
            count += 1;
        }
        break :blk .{ .id = first_id, .count = count, .revision = revision };
    };
    if (group.count == 0) return 0;
    const verified = try verifyDuplicates(group.id);
    if (!std.meta.eql(group.revision, verified.revision)) return error.ConcurrentCatalogChange;
    if (verified.verified_count != group.count) return 0;
    return @intCast(verified.verified_count);
}

pub fn lookupFile(id: i32, path: ?[]const u8) !?Candidate {
    lock();
    defer mutex.unlock();
    const stmt = if (path != null)
        try cachedStmtLocked(.lookup_file_by_path, "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0 FROM files WHERE path=?")
    else
        try cachedStmtLocked(.lookup_file_by_id, "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0 FROM files WHERE id=?");
    defer releaseCachedStmt(stmt);
    if (path) |value| try bindText(stmt, 1, value) else try bindInt(stmt, 1, id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    if (c.sqlite3_column_bytes(stmt, 2) >= @sizeOf(@FieldType(Candidate, "path")) or c.sqlite3_column_bytes(stmt, 3) >= @sizeOf(@FieldType(Candidate, "name"))) return error.ResultPathTooLong;
    return try candidateAt(stmt);
}

/// Copies the full stored path for `id` without fixed-buffer truncation.
pub fn filePath(allocator: std.mem.Allocator, id: i32) !?[]u8 {
    lock();
    defer mutex.unlock();
    const stmt = try cachedStmtLocked(.file_path_by_id, "SELECT path FROM files WHERE id=?");
    defer releaseCachedStmt(stmt);
    try bindInt(stmt, 1, id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return try allocator.dupe(u8, columnSlice(stmt, 0));
}

/// Establish a full-byte move proof during admitted background analysis, without
/// holding SQLite's metadata mutex during I/O or changing the public hash policy.
pub fn captureMoveIdentity(file_id: i32, expected_hash: i64, cancel: @import("cancellation.zig").Token) !void {
    const source = blk: {
        lock();
        defer mutex.unlock();
        const stmt = try prepareLocked("SELECT f.path,f.content_hash,f.file_size,f.mtime_ns,f.identity_kind,f.hash_algorithm,m.sha256 FROM files f LEFT JOIN file_move_identities m ON m.file_id=f.id WHERE f.id=?");
        defer _ = c.sqlite3_finalize(stmt);
        try bindInt(stmt, 1, file_id);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return error.FileNotFound;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const identity = try columnIdentity(stmt, 1);
        if (identity.hash != expected_hash) return error.StaleContentIdentity;
        if (columnDigest(stmt, 6) != null) return;
        break :blk .{ .path = try std.heap.c_allocator.dupe(u8, columnSlice(stmt, 0)), .identity = identity, .serial = connection_serial };
    };
    defer std.heap.c_allocator.free(source.path);
    var file = try file_identity.Source.init(sync.blockingIo(), source.path, source.identity);
    defer file.deinit();
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < file.stat.size) {
        if (cancel.isCancelled()) return error.Cancelled;
        try query_cancel.check();
        const count: usize = @intCast(@min(buffer.len, file.stat.size - offset));
        if (try (@import("audio_file.zig").Reader{ .handle = &file.file, .io = file.io, .size = file.stat.size }).readAll(buffer[0..count], offset) != count) return error.StaleContentIdentity;
        sha.update(buffer[0..count]);
        offset += count;
    }
    try file.confirm();
    if (cancel.isCancelled()) return error.Cancelled;
    lock();
    defer mutex.unlock();
    if (connection_serial != source.serial) return error.ConcurrentCatalogChange;
    const stmt = try prepareLocked("SELECT COUNT(*) FROM files WHERE id=? AND path=? AND content_hash=? AND file_size=? AND mtime_ns=?");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, file_id);
    try bindText(stmt, 2, source.path);
    try bindInt64(stmt, 3, source.identity.hash);
    try bindInt64(stmt, 4, source.identity.size);
    try bindInt64(stmt, 5, source.identity.mtime_ns);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW or c.sqlite3_column_int(stmt, 0) != 1) return error.StaleContentIdentity;
    try saveMoveDigestOn(try handleLocked(), file_id, sha.finalResult());
}

/// Lend the locked catalog connection to the portable annotation module.
pub fn selectsExport(allocator: std.mem.Allocator) ![:0]u8 {
    lock();
    defer mutex.unlock();
    return (selects.Catalog{ .handle = try handleLocked() }).exportJSON(allocator);
}
pub fn selectsImport(allocator: std.mem.Allocator, bytes: []const u8) !selects.Report {
    lock();
    defer mutex.unlock();
    return (selects.Catalog{ .handle = try handleLocked() }).importJSON(allocator, bytes);
}
pub fn selectsSeed(allocator: std.mem.Allocator, bytes: []const u8) !void {
    lock();
    defer mutex.unlock();
    try (selects.Catalog{ .handle = try handleLocked() }).seedFavourites(allocator, bytes);
}
pub fn selectsEdit(file_id: i32, kind: selects.Kind, name: []const u8, start: i64, end: i64, enabled: bool) !void {
    lock();
    defer mutex.unlock();
    try (selects.Catalog{ .handle = try handleLocked() }).edit(file_id, kind, name, start, end, enabled);
}
pub fn selectsRename(kind: selects.Kind, old_name: []const u8, new_name: []const u8) !void {
    lock();
    defer mutex.unlock();
    try (selects.Catalog{ .handle = try handleLocked() }).rename(kind, old_name, new_name);
}
pub fn selectsRelink(allocator: std.mem.Allocator, id: []const u8, file_id: i32) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    lock();
    defer mutex.unlock();
    try (selects.Catalog{ .handle = try handleLocked() }).relink(arena.allocator(), id, file_id);
}
pub fn selectsRemoveReference(id: []const u8) !void {
    lock();
    defer mutex.unlock();
    try (selects.Catalog{ .handle = try handleLocked() }).removeReference(id);
}
pub fn selectsList(allocator: std.mem.Allocator, kind: selects.Kind, name: []const u8, folder: ?i32, after_id: i32, limit: usize) ![]Candidate {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked("SELECT f.id,f.folder_id,f.path,f.name,f.duration_ms,f.content_hash,f.search_text,0.0 FROM files f JOIN user_sources s ON s.file_id=f.id WHERE f.id>?1 AND (?2 IS NULL OR f.folder_id=?2) AND ((?3=0 AND s.favourite=1) OR (?3=1 AND EXISTS(SELECT 1 FROM user_tags t WHERE t.source_id=s.id AND t.name=?4)) OR (?3=2 AND EXISTS(SELECT 1 FROM user_collections t WHERE t.source_id=s.id AND t.name=?4))) ORDER BY f.id LIMIT ?5");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, after_id);
    try bindOptionalInt(stmt, 2, folder);
    try bindInt64(stmt, 3, @backingInt(kind));
    try bindText(stmt, 4, name);
    try bindInt64(stmt, 5, @intCast(limit));
    return collectCandidates(allocator, stmt, limit);
}

pub fn categoryValue(index: u32, count: u32) !@import("types.zig").WSCategory {
    if (index >= ucs.entries.len) return error.InvalidStoredCategory;
    const entry = ucs.entries[index];
    var result = std.mem.zeroes(@import("types.zig").WSCategory);
    result.struct_size = @sizeOf(@import("types.zig").WSCategory);
    result.version = 1;
    result.index = index;
    result.file_count = count;
    inline for (.{ .{ "cat_id", entry.id }, .{ "category", entry.category }, .{ "subcategory", entry.subcategory }, .{ "taxonomy_version", ucs.version } }) |field| {
        const dest = &@field(result, field[0]);
        if (field[1].len >= dest.len) return error.CategoryTooLong;
        @memcpy(dest[0..field[1].len], field[1]);
    }
    return result;
}

pub fn categoryList(folder: ?i32, out: []@import("types.zig").WSCategory) !usize {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked("SELECT ucs_id,COUNT(*) FROM files WHERE ucs_id IS NOT NULL AND (?1 IS NULL OR folder_id=?1) GROUP BY ucs_id ORDER BY ucs_id");
    defer _ = c.sqlite3_finalize(stmt);
    try bindOptionalInt(stmt, 1, folder);
    var count: usize = 0;
    while (count < out.len) : (count += 1) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        out[count] = try categoryValue(@intCast(c.sqlite3_column_int64(stmt, 0)), @intCast(@min(c.sqlite3_column_int64(stmt, 1), std.math.maxInt(u32))));
    }
    return count;
}

pub fn fileCategory(file_id: i32) !?@import("types.zig").WSCategory {
    lock();
    defer mutex.unlock();
    const stmt = try cachedStmtLocked(.file_category_by_id, "SELECT ucs_id FROM files WHERE id=? AND ucs_id IS NOT NULL");
    defer releaseCachedStmt(stmt);
    try bindInt(stmt, 1, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return try categoryValue(@intCast(c.sqlite3_column_int64(stmt, 0)), 1);
}

pub fn fileMetadata(file_id: i32) !?@import("types.zig").WSFileMetadata {
    lock();
    defer mutex.unlock();
    const stmt = try cachedStmtLocked(.file_metadata_by_id, "SELECT f.content_hash,f.file_size,f.mtime_ns,m.channels,m.sample_rate,m.bit_depth,m.encoding,m.limited FROM files f JOIN file_audio_metadata m ON m.file_id=f.id WHERE f.id=?");
    defer releaseCachedStmt(stmt);
    try bindInt(stmt, 1, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    const metadata = columnTechnical(stmt, 3) orelse return error.InvalidStoredMetadata;
    var result = std.mem.zeroes(@import("types.zig").WSFileMetadata);
    result.struct_size = @sizeOf(@TypeOf(result));
    result.version = 1;
    result.file_id = file_id;
    result.content_hash = c.sqlite3_column_int64(stmt, 0);
    result.file_size = c.sqlite3_column_int64(stmt, 1);
    result.mtime_ns = c.sqlite3_column_int64(stmt, 2);
    result.flags = @intFromBool(metadata.limited);
    inline for (.{ "channels", "sample_rate", "bit_depth", "encoding" }, 0..) |field, i| {
        if (@field(metadata, field)) |value| {
            result.known_fields |= @as(u32, 1) << i;
            @field(result, field) = value;
        }
    }
    return result;
}

pub fn fileIdentity(file_id: i32) !file_identity.Recorded {
    lock();
    defer mutex.unlock();
    const stmt = try cachedStmtLocked(.file_identity_by_id, "SELECT content_hash,file_size,mtime_ns,identity_kind,hash_algorithm FROM files WHERE id=?");
    defer releaseCachedStmt(stmt);
    try bindInt(stmt, 1, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return error.FileNotFound;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return columnIdentity(stmt, 0);
}

fn columnIdentity(stmt: *c.sqlite3_stmt, start: c_int) !file_identity.Recorded {
    return .{
        .hash = c.sqlite3_column_int64(stmt, start),
        .size = c.sqlite3_column_int64(stmt, start + 1),
        .mtime_ns = c.sqlite3_column_int64(stmt, start + 2),
        .kind = std.enums.fromInt(file_identity.Kind, c.sqlite3_column_int(stmt, start + 3)) orelse return error.InvalidStoredIdentity,
        .algorithm = std.enums.fromInt(file_identity.Algorithm, c.sqlite3_column_int(stmt, start + 4)) orelse return error.InvalidStoredIdentity,
    };
}

// Independent read-only WAL snapshot. A final catalog revision check rejects
// close/reopen or publication during filesystem I/O; no live DB mutex is held.
const VerificationConnection = struct {
    handle: *c.sqlite3,
    serial: u64,

    fn init() !VerificationConnection {
        const identity = blk: {
            lock();
            defer mutex.unlock();
            _ = try handleLocked();
            break :blk .{ .path = try std.heap.c_allocator.dupeSentinel(u8, db_path_owned.?, 0), .serial = connection_serial };
        };
        defer std.heap.c_allocator.free(identity.path);
        var opened: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(identity.path.ptr, &opened, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
            if (opened) |handle| _ = c.sqlite3_close_v2(handle);
            return error.DbOpenFailed;
        }
        const h = opened orelse return error.DbOpenFailed;
        errdefer _ = c.sqlite3_close_v2(h);
        try registerVectorFunctions(h);
        if (c.sqlite3_busy_timeout(h, 5000) != c.SQLITE_OK) return error.PragmaFailed;
        try execOn(h, "PRAGMA query_only=ON; PRAGMA cache_size=-2048; BEGIN DEFERRED;");
        c.sqlite3_progress_handler(h, 1000, queryProgress, null);
        return .{ .handle = h, .serial = identity.serial };
    }

    fn deinit(self: VerificationConnection) void {
        c.sqlite3_progress_handler(self.handle, 0, null, null);
        _ = c.sqlite3_exec(self.handle, "ROLLBACK;", null, null, null);
        _ = c.sqlite3_close_v2(self.handle);
    }
};

pub const DuplicateVerification = struct {
    candidate_count: u32 = 0,
    verified_count: u32 = 0,
    bytes_read: u64 = 0,
    revision: [2]u64 = @splat(0),
};

pub fn verifyDuplicates(file_id: i32) !DuplicateVerification {
    try query_cancel.check();
    const connection = try VerificationConnection.init();
    defer connection.deinit();
    var result = DuplicateVerification{ .revision = try catalogRevisionOn(connection.handle, connection.serial) };
    const previous_counter = @import("audio_file.zig").bytes_read;
    @import("audio_file.zig").bytes_read = &result.bytes_read;
    defer {
        @import("audio_file.zig").bytes_read = previous_counter;
        if (previous_counter) |counter| counter.* += result.bytes_read;
    }
    const io = sync.blockingIo();
    const anchor_stmt = try prepareOn(connection.handle, "SELECT path,content_hash,file_size,mtime_ns,identity_kind,hash_algorithm FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(anchor_stmt);
    try bindInt(anchor_stmt, 1, file_id);
    const rc = c.sqlite3_step(anchor_stmt);
    if (rc == c.SQLITE_DONE) return error.FileNotFound;
    if (rc != c.SQLITE_ROW) {
        try query_cancel.check();
        return error.StepFailed;
    }
    const recorded = try columnIdentity(anchor_stmt, 1);
    var anchor = try file_identity.Source.init(io, columnSlice(anchor_stmt, 0), recorded);
    defer anchor.deinit();
    try anchor.validateHash();
    const candidates = try prepareOn(connection.handle, "SELECT id,path,content_hash,file_size,mtime_ns,identity_kind,hash_algorithm FROM files WHERE content_hash=?1 AND identity_kind=?2 AND hash_algorithm=?3 AND file_size=?4 ORDER BY id");
    defer _ = c.sqlite3_finalize(candidates);
    try bindInt64(candidates, 1, recorded.hash);
    try bindInt(candidates, 2, @intCast(@backingInt(recorded.kind)));
    try bindInt(candidates, 3, @intCast(@backingInt(recorded.algorithm)));
    try bindInt64(candidates, 4, recorded.size);
    while (true) {
        try query_cancel.check();
        const step = c.sqlite3_step(candidates);
        if (step == c.SQLITE_DONE) break;
        if (step != c.SQLITE_ROW) {
            try query_cancel.check();
            return error.StepFailed;
        }
        result.candidate_count += 1;
        if (c.sqlite3_column_int(candidates, 0) == file_id) {
            result.verified_count += 1;
            continue;
        }
        var source = try file_identity.Source.init(io, columnSlice(candidates, 1), try columnIdentity(candidates, 2));
        defer source.deinit();
        if (try anchor.equals(&source)) result.verified_count += 1;
    }
    try anchor.confirm();
    try query_cancel.check();
    lock();
    defer mutex.unlock();
    if (!std.meta.eql(result.revision, try catalogRevisionLocked())) return error.ConcurrentCatalogChange;
    return result;
}

pub const FingerprintStorageResult = struct { processed_count: u32 = 0, bytes_before: u64 = 0, bytes_after: u64 = 0 };

/// Repack outside the mutation mutex; publication guards the captured source,
/// original bytes, storage revision and connection. A single SQL update is atomic.
pub fn repackFingerprints(allocator: std.mem.Allocator, max_files: usize) !FingerprintStorageResult {
    if (max_files == 0 or max_files > 1024) return error.InvalidBatchSize;
    var result = FingerprintStorageResult{};
    for (0..max_files) |_| {
        try query_cancel.check();
        const row = blk: {
            lock();
            defer mutex.unlock();
            const stmt = try prepareLocked("SELECT algorithm_id,file_id,source_content_hash,token_count,landmarks FROM file_fingerprints INDEXED BY idx_fingerprint_storage_pending WHERE storage_version=0 ORDER BY algorithm_id,file_id LIMIT 1");
            defer _ = c.sqlite3_finalize(stmt);
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) {
                try query_cancel.check();
                return error.StepFailed;
            }
            const ptr = c.sqlite3_column_blob(stmt, 4) orelse return error.InvalidFingerprintBlob;
            const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 4));
            if (len == 0 or len > fingerprint.MAX_LANDMARKS * 11 + 32) return error.InvalidFingerprintBlob;
            break :blk .{ .serial = connection_serial, .algorithm_id = c.sqlite3_column_int64(stmt, 0), .file_id = c.sqlite3_column_int(stmt, 1), .source_hash = c.sqlite3_column_int64(stmt, 2), .count = c.sqlite3_column_int64(stmt, 3), .bytes = try allocator.dupe(u8, @as([*]const u8, @ptrCast(ptr))[0..len]) };
        };
        defer allocator.free(row.bytes);
        const landmarks = try fingerprint.deserialize(allocator, row.bytes);
        defer allocator.free(landmarks);
        if (landmarks.len != row.count) return error.InvalidFingerprintBlob;
        const compact = try fingerprint.serialize(allocator, landmarks);
        defer allocator.free(compact);
        if (comptime builtin.is_test) if (Testing.before_fingerprint_repack_publish) |hook| hook();
        try query_cancel.check();
        {
            lock();
            defer mutex.unlock();
            try query_cancel.check();
            if (row.serial != connection_serial) return error.IndexSnapshotChanged;
            const update = try prepareLocked("UPDATE file_fingerprints SET landmarks=?1,storage_version=1 WHERE algorithm_id=?2 AND file_id=?3 AND source_content_hash=?4 AND storage_version=0 AND landmarks=?5 AND token_count=?6 AND EXISTS(SELECT 1 FROM files WHERE id=?3 AND content_hash=?4)");
            defer _ = c.sqlite3_finalize(update);
            if (c.sqlite3_bind_blob(update, 1, compact.ptr, @intCast(compact.len), ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
            try bindInt64(update, 2, row.algorithm_id);
            try bindInt(update, 3, row.file_id);
            try bindInt64(update, 4, row.source_hash);
            if (c.sqlite3_bind_blob(update, 5, row.bytes.ptr, @intCast(row.bytes.len), ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
            try bindInt64(update, 6, row.count);
            if (c.sqlite3_step(update) != c.SQLITE_DONE) {
                try query_cancel.check();
                return error.UpdateFailed;
            }
            if (c.sqlite3_changes(try handleLocked()) != 1) return error.StaleContentHash;
        }
        result.processed_count += 1;
        result.bytes_before += row.bytes.len;
        result.bytes_after += compact.len;
    }
    try query_cancel.check();
    return result;
}

fn scalarCount(sql: [*:0]const u8, value: i32) !c_int {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked(sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, value);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(stmt, 0);
}

pub fn inspectFile(relative_path: []const u8) !?FileInfo {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked("SELECT id,file_size,mtime_ns,content_hash,waveform IS NOT NULL,identity_kind,hash_algorithm FROM files WHERE relative_path=? LIMIT 1");
    defer _ = c.sqlite3_finalize(stmt);
    try bindText(stmt, 1, relative_path);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return null;
    return .{
        .id = c.sqlite3_column_int64(stmt, 0),
        .file_size = c.sqlite3_column_int64(stmt, 1),
        .mtime_ns = c.sqlite3_column_int64(stmt, 2),
        .content_hash = c.sqlite3_column_int64(stmt, 3),
        .has_waveform = c.sqlite3_column_int(stmt, 4) != 0,
        .identity_kind = std.enums.fromInt(file_identity.Kind, c.sqlite3_column_int(stmt, 5)) orelse return error.InvalidStoredIdentity,
        .hash_algorithm = std.enums.fromInt(file_identity.Algorithm, c.sqlite3_column_int(stmt, 6)) orelse return error.InvalidStoredIdentity,
    };
}

/// Deterministic metadata-only corpus generation for the explicit performance
/// harness. This is not exported through the product ABI.
pub fn insertSyntheticBenchmarkFiles(count: usize) !void {
    if (count > std.math.maxInt(i32)) return error.TooManyBenchmarkFiles;
    lock();
    defer mutex.unlock();
    try execLocked("BEGIN IMMEDIATE;");
    errdefer execLocked("ROLLBACK;") catch {};
    const stmt = try prepareLocked("INSERT INTO files(folder_id,path,relative_path,name,search_text,duration_ms,content_hash,file_size,mtime_ns) VALUES(?,?,?,?,?,?,?,?,?)");
    defer _ = c.sqlite3_finalize(stmt);
    var path_buf: [96]u8 = undefined;
    var relative_buf: [64]u8 = undefined;
    var name_buf: [64]u8 = undefined;
    var search_buf: [128]u8 = undefined;
    for (0..count) |i| {
        _ = c.sqlite3_reset(stmt);
        _ = c.sqlite3_clear_bindings(stmt);
        const category = switch (i % 8) {
            0 => "impact",
            1 => "whoosh",
            2 => "rain",
            3 => "footsteps",
            4 => "engine",
            5 => "ambience",
            6 => "bird",
            else => "water",
        };
        const name = std.fmt.bufPrint(&name_buf, "{s}-{d:0>8}.wav", .{ category, i }) catch return error.BenchmarkFormatFailed;
        const relative = std.fmt.bufPrint(&relative_buf, "set-{d}/{s}", .{ i % 1000, name }) catch return error.BenchmarkFormatFailed;
        const path = std.fmt.bufPrint(&path_buf, "/synthetic/{s}", .{relative}) catch return error.BenchmarkFormatFailed;
        const search_text = std.fmt.bufPrint(&search_buf, "{s} synthetic library field recording variant {d}", .{ category, i % 97 }) catch return error.BenchmarkFormatFailed;
        try bindInt(stmt, 1, @intCast(i % 1000));
        try bindText(stmt, 2, path);
        try bindText(stmt, 3, relative);
        try bindText(stmt, 4, name);
        try bindText(stmt, 5, search_text);
        try bindInt(stmt, 6, @intCast(100 + i % 60_000));
        try bindInt64(stmt, 7, @intCast(i + 1));
        try bindInt64(stmt, 8, @intCast(1000 + i % 1_000_000));
        try bindInt64(stmt, 9, @intCast(i));
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.InsertFailed;
    }
    try execLocked("COMMIT;");
}

pub fn schemaVersion() !i32 {
    lock();
    defer mutex.unlock();
    return userVersionLocked();
}

test "SQLite progress interrupts only the executing query and leaves the connection usable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const path = try std.fmt.allocPrint(std.testing.allocator, "{s}/cancel.sqlite", .{root});
    defer std.testing.allocator.free(path);
    try open(std.testing.allocator, path);
    defer close();
    var request: query_cancel.Request = .{};
    query_cancel.current = &request;
    defer query_cancel.current = null;
    const Callback = struct {
        fn cancelDuringStep(context: ?*c.sqlite3_context, _: c_int, _: [*c]?*c.sqlite3_value) callconv(.c) void {
            query_cancel.current.?.cancel();
            c.sqlite3_result_int(context, 1);
        }
    };
    const handle = try handleLocked();
    try std.testing.expectEqual(c.SQLITE_OK, c.sqlite3_create_function_v2(handle, "cancel_now", 0, c.SQLITE_UTF8, null, Callback.cancelDuringStep, null, null, null));
    // Cancellation is triggered by SQLite itself while the VM is running, not
    // by a sleep or a pre-dispatch check. The progress handler stops the scan.
    const sql = "WITH RECURSIVE n(x) AS (SELECT cancel_now() UNION ALL SELECT x+1 FROM n WHERE x<1000000) SELECT sum(x) FROM n";
    try std.testing.expectEqual(c.SQLITE_INTERRUPT, c.sqlite3_exec(handle, sql, null, null, null));
    try std.testing.expect(query_cancel.isCancelled());
    query_cancel.current = null;
    try std.testing.expectEqual(@as(c_int, 0), try countForFolder(1));
}
