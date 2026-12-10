const std = @import("std");
const builtin = @import("builtin");
const vector = @import("vector.zig");
const fingerprint = @import("fingerprint.zig");
const sync = @import("sync.zig");
const query_cancel = @import("query.zig");
const text_mod = @import("text.zig");
const optimization_schema = @import("schema_optimizations.zig");
const refinement_schema = @import("refinement_schema.zig");
const semantic_blocks = @import("semantic_blocks.zig");
// Only the proven move's source UPDATE may bypass mtime-based invalidation.
// The thread-local scope cannot affect concurrent writers or another file.
threadlocal var verified_move_id: i64 = 0;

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
pub extern fn ws_sqlite_transient() c.sqlite3_destructor_type;

pub const SCHEMA_VERSION: i32 = 20;
/// Rows extracted by an older reader are re-read on the next scan even when
/// the source is unchanged. Version 8 adds compressed durations and drops
/// machine values from XML search text.
const METADATA_EXTRACTION_VERSION = "10";
pub const Testing = if (builtin.is_test) struct {
    pub threadlocal var before_fingerprint_repack_publish: ?*const fn () void = null;
} else struct {};
const file_identity = @import("file_identity.zig");
const storage_schema = @import("storage_schema.zig");
const move_schema = @import("move_schema.zig");
const selects = @import("selects.zig");
const category_schema = @import("category_schema.zig");
const ucs = @import("ucs.zig");
const metadata_schema = @import("metadata_schema.zig");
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
    return catalogRevisionOn(try handleLocked(), connection_serial);
}

fn catalogRevisionOn(handle: *c.sqlite3, serial: u64) ![2]u64 {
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

/// One schema upgrade, applied by `migrateLocked` in order. Released schemas
/// before 10 share one step that recreates their derived tables.
const MigrationStep = struct {
    from: []const i32,
    to: i32,
    apply: *const fn (version: i32) anyerror!void,
};

const migration_steps = [_]MigrationStep{
    .{ .from = &.{ 0, 3, 4, 5, 6, 7, 8, 9 }, .to = 11, .apply = migrateLegacyLocked },
    .{ .from = &.{10}, .to = 11, .apply = migrate10Locked },
    .{ .from = &.{11}, .to = 12, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(optimization_schema.create);
        }
    }.apply },
    .{ .from = &.{12}, .to = 13, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(refinement_schema.create);
        }
    }.apply },
    .{ .from = &.{13}, .to = 14, .apply = struct {
        fn apply(_: i32) !void {
            try addStorageColumnLocked("files", "identity_kind", "ALTER TABLE files ADD COLUMN identity_kind INTEGER NOT NULL DEFAULT 0 CHECK(identity_kind IN(0,1,2,3));");
            try addStorageColumnLocked("files", "hash_algorithm", "ALTER TABLE files ADD COLUMN hash_algorithm INTEGER NOT NULL DEFAULT 0 CHECK(hash_algorithm IN(0,1));");
            try addStorageColumnLocked("file_fingerprints", "storage_version", "ALTER TABLE file_fingerprints ADD COLUMN storage_version INTEGER NOT NULL DEFAULT 0 CHECK(storage_version IN(0,1));");
            try execLocked(storage_schema.create);
        }
    }.apply },
    .{ .from = &.{14}, .to = 15, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(move_schema.create);
        }
    }.apply },
    .{ .from = &.{15}, .to = 16, .apply = struct {
        fn apply(_: i32) !void {
            try addStorageColumnLocked("files", "description", "ALTER TABLE files ADD COLUMN description TEXT NOT NULL DEFAULT '';");
            try execLocked(metadata_schema.create);
            try execLocked(metadata_schema.rebuild);
        }
    }.apply },
    .{ .from = &.{16}, .to = 17, .apply = struct {
        fn apply(_: i32) !void {
            try addStorageColumnLocked("files", "ucs_id", "ALTER TABLE files ADD COLUMN ucs_id INTEGER CHECK(ucs_id>=0 AND ucs_id<753);");
            try addStorageColumnLocked("file_audio_metadata", "extraction_version", "ALTER TABLE file_audio_metadata ADD COLUMN extraction_version INTEGER NOT NULL DEFAULT 1;");
            try execLocked(category_schema.create);
        }
    }.apply },
    .{ .from = &.{17}, .to = 18, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(selects.schema);
        }
    }.apply },
    .{ .from = &.{18}, .to = 19, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(semantic_blocks.create);
        }
    }.apply },
    .{ .from = &.{19}, .to = 20, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(DROP_DUPLICATE_WAVEFORM_LRU_SQL);
        }
    }.apply },
};

/// Schema 20 drops schema 12's copy of `idx_waveform_tiers_detail_lru`, which
/// doubled index maintenance on every detailed waveform write.
const DROP_DUPLICATE_WAVEFORM_LRU_SQL = "DROP INDEX IF EXISTS idx_waveform_detailed_lru;";

comptime {
    // Every chain ends at the current schema; add a step when bumping it.
    for (migration_steps) |step| std.debug.assert(step.to <= SCHEMA_VERSION);
    std.debug.assert(migration_steps[migration_steps.len - 1].to == SCHEMA_VERSION);
}

fn migrationStep(version: i32) ?MigrationStep {
    for (migration_steps) |step| {
        if (std.mem.indexOfScalar(i32, step.from, version) != null) return step;
    }
    return null;
}

/// Upgrades the catalog to `SCHEMA_VERSION` in one transaction, validating
/// the result before commit; any failure leaves the original schema.
pub fn migrateLocked() !void {
    var version = try userVersionLocked();
    if (version > SCHEMA_VERSION) return error.FutureSchemaVersion;
    if (version == SCHEMA_VERSION) return validateRestoreSchema(try handleLocked(), version, true);
    if (migrationStep(version) == null) return error.UnsupportedSchemaVersion;
    try execLocked("BEGIN IMMEDIATE;");
    errdefer execLocked("ROLLBACK;") catch {};
    while (version < SCHEMA_VERSION) {
        const step = migrationStep(version) orelse return error.UnsupportedSchemaVersion;
        try step.apply(version);
        version = step.to;
    }
    try execLocked(std.fmt.comptimePrint("PRAGMA user_version={d};", .{SCHEMA_VERSION}));
    try validateRestoreSchema(try handleLocked(), SCHEMA_VERSION, true);
    try execLocked("COMMIT;");
}

/// Released schemas 0 and 3–9: create or recreate every table through v11.
fn migrateLegacyLocked(version: i32) !void {
    if (version == 0) {
        try execLocked("CREATE TABLE files (" ++
            "id INTEGER PRIMARY KEY AUTOINCREMENT," ++
            "folder_id INTEGER NOT NULL," ++
            "path TEXT NOT NULL UNIQUE," ++
            "relative_path TEXT NOT NULL DEFAULT ''," ++
            "name TEXT NOT NULL," ++
            "search_text TEXT NOT NULL DEFAULT ''," ++
            "duration_ms INTEGER NOT NULL DEFAULT 0," ++
            "content_hash INTEGER NOT NULL DEFAULT 0," ++
            "waveform BLOB," ++
            "file_size INTEGER NOT NULL DEFAULT -1," ++
            "mtime_ns INTEGER NOT NULL DEFAULT -1" ++
            ");");
        try createDerivedSchemaLocked();
    } else if (version == 3) {
        // v3's canonical rows remain in place. Drop any synchronization
        // triggers first: triggers attached to files survive dropping FTS tables.
        try execLocked("DROP TRIGGER IF EXISTS files_ai;");
        try execLocked("DROP TRIGGER IF EXISTS files_ad;");
        try execLocked("DROP TRIGGER IF EXISTS files_au;");
        try execLocked("DROP TABLE IF EXISTS files_fts;");
        try execLocked("DROP TABLE IF EXISTS files_trigram;");
        try execLocked("ALTER TABLE files ADD COLUMN file_size INTEGER NOT NULL DEFAULT -1;");
        try execLocked("ALTER TABLE files ADD COLUMN mtime_ns INTEGER NOT NULL DEFAULT -1;");
        try createDerivedSchemaLocked();
    }

    // Each of these tables arrived in the version named here.
    if (version < 5) try createSemanticSchemaLocked();
    if (version < 6) try createFailureSchemaLocked();
    if (version < 7) try createFingerprintSchemaLocked();
    if (version < 8) try createAcousticGroupSchemaLocked();
    if (version < 9) try createWaveformAnalysisSchemaLocked();
    try createWaveformTierSchemaLocked();
    try execLocked("DELETE FROM waveform_analyses;");
    try execLocked(QUANTIZED_INDEX_SQL);
}

fn migrate10Locked(_: i32) !void {
    // Development schema-v10 databases created before the resumable cursor
    // was added are upgraded in place.
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN universal_cursor_file_id INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN universal_scan_complete INTEGER NOT NULL DEFAULT 0 CHECK(universal_scan_complete IN (0,1));") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN waveform_claimed_file_id INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN waveform_claim_token INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN waveform_claim_until_ns INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_failures ADD COLUMN source_file_size INTEGER NOT NULL DEFAULT -1;") catch {};
    execLocked("ALTER TABLE waveform_failures ADD COLUMN source_mtime_ns INTEGER NOT NULL DEFAULT -1;") catch {};
    // Early development-v10 failures lacked complete identity. They cannot
    // safely block or be updated as current-source failures, so reclaim them.
    try execLocked("UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1 AND EXISTS(SELECT 1 FROM waveform_failures WHERE source_file_size<0 OR source_mtime_ns<0);");
    try execLocked("DELETE FROM waveform_failures WHERE source_file_size<0 OR source_mtime_ns<0;");
    execLocked("CREATE TRIGGER IF NOT EXISTS waveform_files_ai AFTER INSERT ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;") catch {};
    execLocked("CREATE TRIGGER IF NOT EXISTS waveform_tier_rescan_au AFTER UPDATE OF file_size,mtime_ns,content_hash ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;") catch {};
    execLocked("DROP TRIGGER IF EXISTS waveform_claim_source_changed;") catch {};
    execLocked("CREATE TRIGGER waveform_claim_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files WHEN (old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash) AND NOT ((old.file_size<0 OR old.mtime_ns<0) AND old.content_hash=new.content_hash) BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=new.id; END;") catch {};
    execLocked("CREATE TRIGGER IF NOT EXISTS waveform_claim_file_ad AFTER DELETE ON files BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=old.id; END;") catch {};
    try execLocked(QUANTIZED_INDEX_SQL);
}

fn addStorageColumnLocked(comptime table: []const u8, comptime name: []const u8, sql: [*:0]const u8) !void {
    var stmt: ?*c.sqlite3_stmt = null;
    const rc = c.sqlite3_prepare_v2(try handleLocked(), "SELECT " ++ name ++ " FROM " ++ table ++ " LIMIT 0", -1, &stmt, null);
    defer if (stmt) |value| {
        _ = c.sqlite3_finalize(value);
    };
    if (rc == c.SQLITE_OK) return;
    if (rc != c.SQLITE_ERROR) return error.PrepareFailed;
    try execLocked(sql);
}

fn createDerivedSchemaLocked() !void {
    try execLocked("CREATE UNIQUE INDEX IF NOT EXISTS idx_files_folder_relative ON files(folder_id, relative_path);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_folder_name ON files(folder_id, name COLLATE NOCASE);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_name ON files(name COLLATE NOCASE);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_folder_duration ON files(folder_id, duration_ms);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_duration ON files(duration_ms);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_hash ON files(content_hash);");

    try execLocked("CREATE VIRTUAL TABLE files_fts USING fts5(" ++
        "search_text, name, content='files', content_rowid='id'," ++
        "tokenize='unicode61 remove_diacritics 1'" ++
        ");");
    try execLocked("CREATE VIRTUAL TABLE files_trigram USING fts5(" ++
        "search_text, content='files', content_rowid='id', tokenize='trigram'" ++
        ");");
    try execLocked("CREATE TRIGGER files_ai AFTER INSERT ON files BEGIN " ++
        "INSERT INTO files_fts(rowid,search_text,name) VALUES(new.id,new.search_text,new.name);" ++
        "INSERT INTO files_trigram(rowid,search_text) VALUES(new.id,new.search_text);" ++
        "END;");
    try execLocked("CREATE TRIGGER files_ad AFTER DELETE ON files BEGIN " ++
        "INSERT INTO files_fts(files_fts,rowid,search_text,name) VALUES('delete',old.id,old.search_text,old.name);" ++
        "INSERT INTO files_trigram(files_trigram,rowid,search_text) VALUES('delete',old.id,old.search_text);" ++
        "END;");
    try execLocked("CREATE TRIGGER files_au AFTER UPDATE OF search_text,name ON files BEGIN " ++
        "INSERT INTO files_fts(files_fts,rowid,search_text,name) VALUES('delete',old.id,old.search_text,old.name);" ++
        "INSERT INTO files_fts(rowid,search_text,name) VALUES(new.id,new.search_text,new.name);" ++
        "INSERT INTO files_trigram(files_trigram,rowid,search_text) VALUES('delete',old.id,old.search_text);" ++
        "INSERT INTO files_trigram(rowid,search_text) VALUES(new.id,new.search_text);" ++
        "END;");
    try execLocked("INSERT INTO files_fts(files_fts) VALUES('rebuild');");
    try execLocked("INSERT INTO files_trigram(files_trigram) VALUES('rebuild');");
}

fn createFingerprintSchemaLocked() !void {
    try execLocked("CREATE TABLE fingerprint_algorithms (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT," ++
        "algorithm_key TEXT NOT NULL UNIQUE" ++
        ");");
    try execLocked("CREATE TABLE file_fingerprints (" ++
        "algorithm_id INTEGER NOT NULL REFERENCES fingerprint_algorithms(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "token_count INTEGER NOT NULL CHECK(token_count>=0)," ++
        "landmarks BLOB NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id)" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE TABLE fingerprint_postings (" ++
        "algorithm_id INTEGER NOT NULL," ++
        "token_hash INTEGER NOT NULL," ++
        "file_id INTEGER NOT NULL," ++
        "PRIMARY KEY(algorithm_id,token_hash,file_id)," ++
        "FOREIGN KEY(algorithm_id,file_id) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_fingerprint_postings_file ON fingerprint_postings(algorithm_id,file_id);");
    try execLocked("CREATE TABLE fingerprint_failures (" ++
        "algorithm_id INTEGER NOT NULL REFERENCES fingerprint_algorithms(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "error_code TEXT NOT NULL," ++
        "detail TEXT NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id)" ++
        ") WITHOUT ROWID;");
}

fn createAcousticGroupSchemaLocked() !void {
    try execLocked("CREATE TABLE acoustic_edges (" ++
        "algorithm_id INTEGER NOT NULL," ++
        "file_id_a INTEGER NOT NULL," ++
        "file_id_b INTEGER NOT NULL," ++
        "score_ppm INTEGER NOT NULL," ++
        "aligned INTEGER NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id_a,file_id_b)," ++
        "CHECK(file_id_a<file_id_b)," ++
        "FOREIGN KEY(algorithm_id,file_id_a) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE," ++
        "FOREIGN KEY(algorithm_id,file_id_b) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_acoustic_edges_b ON acoustic_edges(algorithm_id,file_id_b,file_id_a);");
    try execLocked("CREATE TABLE acoustic_groups (" ++
        "algorithm_id INTEGER NOT NULL," ++
        "file_id INTEGER NOT NULL," ++
        "group_id INTEGER NOT NULL," ++
        "member_count INTEGER NOT NULL," ++
        "confidence_ppm INTEGER NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id)," ++
        "FOREIGN KEY(algorithm_id,file_id) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_acoustic_groups_group ON acoustic_groups(algorithm_id,group_id,file_id);");
    try execLocked("CREATE TABLE acoustic_group_state (algorithm_id INTEGER PRIMARY KEY REFERENCES fingerprint_algorithms(id) ON DELETE CASCADE,dirty INTEGER NOT NULL CHECK(dirty IN (0,1))) WITHOUT ROWID;");
    try execLocked("INSERT INTO acoustic_group_state(algorithm_id,dirty) SELECT id,0 FROM fingerprint_algorithms;");
    try execLocked("CREATE TRIGGER acoustic_edges_ai AFTER INSERT ON acoustic_edges BEGIN INSERT INTO acoustic_group_state(algorithm_id,dirty) VALUES(new.algorithm_id,1) ON CONFLICT(algorithm_id) DO UPDATE SET dirty=1; END;");
    try execLocked("CREATE TRIGGER acoustic_edges_ad AFTER DELETE ON acoustic_edges BEGIN INSERT INTO acoustic_group_state(algorithm_id,dirty) VALUES(old.algorithm_id,1) ON CONFLICT(algorithm_id) DO UPDATE SET dirty=1; END;");
    try execLocked("INSERT INTO acoustic_groups(algorithm_id,file_id,group_id,member_count,confidence_ppm) SELECT algorithm_id,file_id,file_id,1,0 FROM file_fingerprints;");
}

fn createWaveformAnalysisSchemaLocked() !void {
    try execLocked("CREATE TABLE waveform_analyses (" ++
        "file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE," ++
        "blob BLOB NOT NULL" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE TRIGGER waveform_analysis_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files " ++
        "WHEN old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash BEGIN " ++
        "DELETE FROM waveform_analyses WHERE file_id=new.id; END;");
}

fn createWaveformTierSchemaLocked() !void {
    try execLocked("DROP TRIGGER IF EXISTS waveform_analysis_source_changed;");
    try execLocked("CREATE TABLE waveform_tiers (" ++
        "file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "source_file_size INTEGER NOT NULL," ++
        "source_mtime_ns INTEGER NOT NULL," ++
        "codec_version INTEGER NOT NULL," ++
        "universal_blob BLOB NOT NULL," ++
        "universal_bytes INTEGER NOT NULL CHECK(universal_bytes>0 AND universal_bytes=length(universal_blob))," ++
        "detailed_blob BLOB," ++
        "detailed_bytes INTEGER NOT NULL DEFAULT 0 CHECK((detailed_blob IS NULL AND detailed_bytes=0) OR (detailed_blob IS NOT NULL AND detailed_bytes=length(detailed_blob)))," ++
        "detailed_access_ns INTEGER NOT NULL DEFAULT 0" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_waveform_tiers_detail_lru ON waveform_tiers(detailed_access_ns,file_id) WHERE detailed_blob IS NOT NULL;");
    try execLocked("CREATE TABLE waveform_cache_state (" ++
        "singleton INTEGER PRIMARY KEY CHECK(singleton=1)," ++
        "detailed_budget_bytes INTEGER NOT NULL CHECK(detailed_budget_bytes>=0 AND detailed_budget_bytes<=536870912)," ++
        "universal_cursor_file_id INTEGER NOT NULL DEFAULT 0," ++
        "universal_scan_complete INTEGER NOT NULL DEFAULT 0 CHECK(universal_scan_complete IN (0,1))," ++
        "waveform_claimed_file_id INTEGER NOT NULL DEFAULT 0," ++
        "waveform_claim_token INTEGER NOT NULL DEFAULT 0," ++
        "waveform_claim_until_ns INTEGER NOT NULL DEFAULT 0" ++
        ") WITHOUT ROWID;");
    try execLocked("INSERT INTO waveform_cache_state(singleton,detailed_budget_bytes,universal_cursor_file_id,universal_scan_complete,waveform_claimed_file_id,waveform_claim_token,waveform_claim_until_ns) VALUES(1,268435456,0,0,0,0,0);");
    try execLocked("CREATE TABLE waveform_failures (" ++
        "file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "source_file_size INTEGER NOT NULL," ++
        "source_mtime_ns INTEGER NOT NULL," ++
        "permanent INTEGER NOT NULL CHECK(permanent IN (0,1))," ++
        "attempt_count INTEGER NOT NULL DEFAULT 1 CHECK(attempt_count>0)," ++
        "retry_after_ns INTEGER NOT NULL DEFAULT 0," ++
        "detail TEXT NOT NULL DEFAULT ''" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE TRIGGER waveform_analysis_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files " ++
        "WHEN old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash BEGIN " ++
        "DELETE FROM waveform_analyses WHERE file_id=new.id; " ++
        "DELETE FROM waveform_tiers WHERE file_id=new.id; " ++
        "DELETE FROM waveform_failures WHERE file_id=new.id; " ++
        "UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER waveform_files_ai AFTER INSERT ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER waveform_tier_rescan_au AFTER UPDATE OF file_size,mtime_ns,content_hash ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER waveform_claim_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files WHEN (old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash) AND NOT ((old.file_size<0 OR old.mtime_ns<0) AND old.content_hash=new.content_hash) BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=new.id; END;");
    try execLocked("CREATE TRIGGER waveform_claim_file_ad AFTER DELETE ON files BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=old.id; END;");
}

fn createFailureSchemaLocked() !void {
    try execLocked("CREATE TABLE embedding_failures (" ++
        "model_id INTEGER NOT NULL REFERENCES embedding_models(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "error_code TEXT NOT NULL," ++
        "detail TEXT NOT NULL," ++
        "PRIMARY KEY(model_id,file_id)" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_embedding_failures_file ON embedding_failures(file_id);");
}

fn createSemanticSchemaLocked() !void {
    try execLocked("CREATE TABLE embedding_models (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT," ++
        "model_key TEXT NOT NULL UNIQUE," ++
        "dimension INTEGER NOT NULL CHECK(dimension>0 AND dimension<=65536)," ++
        "vector_format TEXT NOT NULL" ++
        ");");
    try execLocked("CREATE TABLE file_embeddings (" ++
        "model_id INTEGER NOT NULL REFERENCES embedding_models(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "vector BLOB NOT NULL," ++
        "PRIMARY KEY(model_id,file_id)" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_file_embeddings_file ON file_embeddings(file_id);");
    try execLocked("CREATE TABLE semantic_state (" ++
        "singleton INTEGER PRIMARY KEY CHECK(singleton=1)," ++
        "active_model_id INTEGER REFERENCES embedding_models(id) ON DELETE SET NULL," ++
        "generation INTEGER NOT NULL DEFAULT 0" ++
        ");");
    try execLocked("INSERT INTO semantic_state(singleton,active_model_id,generation) VALUES(1,NULL,0);");
    try execLocked("CREATE TRIGGER file_embeddings_ai AFTER INSERT ON file_embeddings BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER file_embeddings_ad AFTER DELETE ON file_embeddings BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER file_embeddings_au AFTER UPDATE ON file_embeddings BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER embedding_models_ad AFTER DELETE ON embedding_models BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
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

// Caller holds index_connection_mutex, so the captured catalog cannot be closed
// or replaced until this short-lived connection has finalized its statements.
const IndexConnection = struct {
    handle: *c.sqlite3,
    serial: u64,

    fn init() !IndexConnection {
        const identity = blk: {
            lock();
            defer mutex.unlock();
            _ = try handleLocked();
            break :blk .{ .path = try std.heap.c_allocator.dupeSentinel(u8, db_path_owned.?, 0), .serial = connection_serial };
        };
        defer std.heap.c_allocator.free(identity.path);
        var opened: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2(identity.path.ptr, &opened, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
            if (opened) |h| _ = c.sqlite3_close_v2(h);
            return error.DbOpenFailed;
        }
        const h = opened orelse return error.DbOpenFailed;
        errdefer _ = c.sqlite3_close_v2(h);
        try registerVectorFunctions(h);
        if (c.sqlite3_busy_timeout(h, 5000) != c.SQLITE_OK) return error.PragmaFailed;
        try execOn(h, "PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-8192; PRAGMA temp_store=FILE; PRAGMA temp.cache_size=-2048;");
        return .{ .handle = h, .serial = identity.serial };
    }

    fn deinit(self: IndexConnection) void {
        _ = c.sqlite3_close_v2(self.handle);
    }
};

// Discardable disk-backed manifests. SQLite deletes its anonymous temp DB on
// close, including cancellation/error paths. Only publication touches live files.
pub const IndexStage = struct {
    handle: *c.sqlite3,
    folder_id: i32,
    revision: [2]u64,
    lookup: *c.sqlite3_stmt,
    insert: *c.sqlite3_stmt,
    retain: *c.sqlite3_stmt,
    observed: *c.sqlite3_stmt,
    old_count: usize,
    folder_has_rows: bool = false,
    read: ?*c.sqlite3_stmt = null,
    move_candidate: ?*c.sqlite3_stmt = null,
    root: ?[]const u8 = null,
    observed_prefix: ?[]u8 = null,
    uniform_prefix: bool = true,
    move_indexes_ready: bool = false,

    pub fn init(folder_id: i32, cancel: ?*const std.atomic.Value(bool)) !IndexStage {
        return initForSubtrees(folder_id, &.{}, cancel);
    }

    pub fn initForSubtrees(folder_id: i32, subtrees: []const []const u8, cancel: ?*const std.atomic.Value(bool)) !IndexStage {
        index_connection_mutex.lock();
        defer index_connection_mutex.unlock();
        const live = try IndexConnection.init();
        defer live.deinit();
        var opened: ?*c.sqlite3 = null;
        if (c.sqlite3_open_v2("", &opened, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
            if (opened) |h| {
                _ = c.sqlite3_close_v2(h);
            }
            return error.StageOpenFailed;
        }
        const h = opened.?;
        errdefer _ = c.sqlite3_close_v2(h);
        // ponytail: disposable staging needs no crash recovery; the live index
        // still publishes atomically with its normal WAL transaction.
        if (c.sqlite3_exec(h, "PRAGMA journal_mode=OFF; PRAGMA cache_size=-2048; PRAGMA temp_store=FILE; CREATE TABLE old_files(relative_path TEXT PRIMARY KEY,file_size INTEGER,mtime_ns INTEGER,content_hash INTEGER,file_id INTEGER NOT NULL,identity_kind INTEGER,hash_algorithm INTEGER,seen INTEGER NOT NULL DEFAULT 0 CHECK(seen IN (0,1,2,4)),sha256 BLOB,metadata_current INTEGER) WITHOUT ROWID; CREATE TABLE scanned(relative_path TEXT PRIMARY KEY,path TEXT,name TEXT,search_text TEXT,duration_ms INTEGER,content_hash INTEGER,file_size INTEGER,mtime_ns INTEGER,identity_kind INTEGER,hash_algorithm INTEGER,sha256 BLOB,description TEXT,channels INTEGER,sample_rate INTEGER,bit_depth INTEGER,encoding INTEGER,limited INTEGER,ucs_id INTEGER) WITHOUT ROWID; BEGIN;", null, null, null) != c.SQLITE_OK) return error.StageOpenFailed;
        const copy = try prepareOn(h, "INSERT OR IGNORE INTO old_files(relative_path,file_size,mtime_ns,content_hash,file_id,identity_kind,hash_algorithm,sha256,metadata_current) VALUES(?,?,?,?,?,?,?,?,?)");
        defer _ = c.sqlite3_finalize(copy);
        try execOn(live.handle, "BEGIN DEFERRED;");
        errdefer execOn(live.handle, "ROLLBACK;") catch {};
        const revision = try catalogRevisionOn(live.handle, live.serial);
        var old_count: usize = 0;
        var folder_has_rows = false;
        var observed_prefix: ?[]u8 = null;
        errdefer if (observed_prefix) |p| std.heap.c_allocator.free(p);
        var uniform_prefix = true;

        if (subtrees.len > 0) {
            const exists_stmt = try prepareOn(live.handle, "SELECT EXISTS(SELECT 1 FROM files WHERE folder_id=?)");
            defer _ = c.sqlite3_finalize(exists_stmt);
            try bindInt(exists_stmt, 1, folder_id);
            if (c.sqlite3_step(exists_stmt) != c.SQLITE_ROW) return error.StepFailed;
            folder_has_rows = c.sqlite3_column_int(exists_stmt, 0) != 0;
            if (folder_has_rows) {
                // "dir/" through "dir0" ('/' + 1) bounds exactly the paths below dir
                // using idx_files_folder_relative without copying unrelated subtrees.
                const old = try prepareOn(live.handle, "SELECT f.relative_path,f.file_size,f.mtime_ns,f.content_hash,f.id,f.identity_kind,f.hash_algorithm,m.sha256,(a.file_id IS NOT NULL AND a.extraction_version=" ++ METADATA_EXTRACTION_VERSION ++ "),f.path FROM files f LEFT JOIN file_move_identities m ON m.file_id=f.id LEFT JOIN file_audio_metadata a ON a.file_id=f.id WHERE f.folder_id=?1 AND f.relative_path>=?2||'/' AND f.relative_path<?2||'0' ORDER BY f.relative_path");
                defer _ = c.sqlite3_finalize(old);
                try bindInt(old, 1, folder_id);
                for (subtrees) |subtree| {
                    _ = c.sqlite3_reset(old);
                    try bindText(old, 2, subtree);
                    try copyStagedRows(old, copy, &old_count, &observed_prefix, &uniform_prefix, cancel);
                }
            }
        } else {
            const old = try prepareOn(live.handle, "SELECT f.relative_path,f.file_size,f.mtime_ns,f.content_hash,f.id,f.identity_kind,f.hash_algorithm,m.sha256,(a.file_id IS NOT NULL AND a.extraction_version=" ++ METADATA_EXTRACTION_VERSION ++ "),f.path FROM files f LEFT JOIN file_move_identities m ON m.file_id=f.id LEFT JOIN file_audio_metadata a ON a.file_id=f.id WHERE f.folder_id=? ORDER BY f.relative_path");
            defer _ = c.sqlite3_finalize(old);
            try bindInt(old, 1, folder_id);
            try copyStagedRows(old, copy, &old_count, &observed_prefix, &uniform_prefix, cancel);
            folder_has_rows = old_count > 0;
        }
        try execOn(live.handle, "COMMIT;");
        const lookup = try prepareOn(h, "SELECT file_size,mtime_ns,content_hash FROM old_files WHERE relative_path=?");
        errdefer _ = c.sqlite3_finalize(lookup);
        const insert = try prepareOn(h, "INSERT INTO scanned VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)");
        errdefer _ = c.sqlite3_finalize(insert);
        // 0 = absent from walk, 1 = retained unchanged, 2 = full staged record.
        // A repeated observation violates CHECK rather than accepting ambiguity.
        const retain = try prepareOn(h, "UPDATE old_files SET seen=CASE WHEN seen=0 THEN 1 ELSE 3 END WHERE relative_path=?1 AND (?2<0 OR (file_size>=0 AND file_size=?2 AND mtime_ns=?3 AND metadata_current=1 AND identity_kind!=0 AND hash_algorithm=1))");
        errdefer _ = c.sqlite3_finalize(retain);
        const observed = try prepareOn(h, "UPDATE old_files SET seen=CASE WHEN seen=0 THEN 2 ELSE 3 END WHERE relative_path=?");
        return .{ .handle = h, .folder_id = folder_id, .revision = revision, .lookup = lookup, .insert = insert, .retain = retain, .observed = observed, .old_count = old_count, .folder_has_rows = folder_has_rows, .observed_prefix = observed_prefix, .uniform_prefix = uniform_prefix };
    }

    fn copyStagedRows(old: *c.sqlite3_stmt, copy: *c.sqlite3_stmt, old_count: *usize, observed_prefix: *?[]u8, uniform_prefix: *bool, cancel: ?*const std.atomic.Value(bool)) !void {
        while (true) {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            const rc = c.sqlite3_step(old);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const rel = columnSlice(old, 0);
            const full_path = columnSlice(old, 9);
            if (uniform_prefix.*) {
                if (full_path.len >= rel.len and std.mem.endsWith(u8, full_path, rel)) {
                    const row_prefix = full_path[0 .. full_path.len - rel.len];
                    if (observed_prefix.*) |existing| {
                        if (!std.mem.eql(u8, existing, row_prefix)) uniform_prefix.* = false;
                    } else {
                        observed_prefix.* = try std.heap.c_allocator.dupe(u8, row_prefix);
                    }
                } else {
                    uniform_prefix.* = false;
                }
            }
            _ = c.sqlite3_reset(copy);
            try bindText(copy, 1, rel);
            for (1..7) |i| try bindInt64(copy, @intCast(i + 1), c.sqlite3_column_int64(old, @intCast(i)));
            try bindOptionalDigest(copy, 8, columnDigest(old, 7));
            try bindInt(copy, 9, c.sqlite3_column_int(old, 8));
            if (c.sqlite3_step(copy) != c.SQLITE_DONE) return error.StageWriteFailed;
            old_count.* += 1;
        }
    }

    pub fn deinit(self: *IndexStage) void {
        if (self.read) |stmt| {
            _ = c.sqlite3_finalize(stmt);
        }
        if (self.move_candidate) |stmt| {
            _ = c.sqlite3_finalize(stmt);
        }
        if (self.observed_prefix) |p| std.heap.c_allocator.free(p);
        _ = c.sqlite3_finalize(self.lookup);
        _ = c.sqlite3_finalize(self.insert);
        _ = c.sqlite3_finalize(self.retain);
        _ = c.sqlite3_finalize(self.observed);
        _ = c.sqlite3_close_v2(self.handle);
    }

    /// Treats every previous file outside `subtrees` (normalized relative
    /// directories) as observed unchanged, so publication retains it and only
    /// files under the subtrees can be added, changed, moved or removed.
    pub fn limitToSubtrees(self: *IndexStage, subtrees: []const []const u8) !void {
        try execOn(self.handle, "UPDATE old_files SET seen=1;");
        // "dir/" through "dir0" ('/' + 1) bounds exactly the paths below dir.
        const reopen = try prepareOn(self.handle, "UPDATE old_files SET seen=0 WHERE relative_path>=?1||'/' AND relative_path<?1||'0'");
        defer _ = c.sqlite3_finalize(reopen);
        for (subtrees) |subtree| {
            _ = c.sqlite3_reset(reopen);
            try bindText(reopen, 1, subtree);
            if (c.sqlite3_step(reopen) != c.SQLITE_DONE) return error.StageWriteFailed;
        }
    }

    pub fn previous(self: *IndexStage, relative_path: []const u8) !?struct { file_size: i64, mtime_ns: i64, content_hash: i64 } {
        _ = c.sqlite3_reset(self.lookup);
        try bindText(self.lookup, 1, relative_path);
        const rc = c.sqlite3_step(self.lookup);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.StageReadFailed;
        return .{ .file_size = c.sqlite3_column_int64(self.lookup, 0), .mtime_ns = c.sqlite3_column_int64(self.lookup, 1), .content_hash = c.sqlite3_column_int64(self.lookup, 2) };
    }

    pub fn append(self: *IndexStage, file: ScannedFile) !void {
        _ = c.sqlite3_reset(self.insert);
        try bindText(self.insert, 1, file.relative_path);
        try bindText(self.insert, 2, file.path);
        try bindText(self.insert, 3, file.name);
        try bindText(self.insert, 4, file.search_text);
        try bindInt(self.insert, 5, file.duration_ms);
        try bindInt64(self.insert, 6, file.content_hash);
        try bindInt64(self.insert, 7, file.file_size);
        try bindInt64(self.insert, 8, file.mtime_ns);
        try bindInt(self.insert, 9, @intCast(@backingInt(file.identity_kind)));
        try bindInt(self.insert, 10, @intCast(@backingInt(file.hash_algorithm)));
        try bindOptionalDigest(self.insert, 11, file.sha256);
        try bindText(self.insert, 12, file.description);
        try bindTechnical(self.insert, 13, file.metadata);
        if (file.ucs_id) |cat| try bindInt64(self.insert, 18, cat) else if (c.sqlite3_bind_null(self.insert, 18) != c.SQLITE_OK) return error.BindFailed;
        if (c.sqlite3_step(self.insert) != c.SQLITE_DONE) return error.StageWriteFailed;
        if (self.old_count == 0) return;
        _ = c.sqlite3_reset(self.observed);
        try bindText(self.observed, 1, file.relative_path);
        if (c.sqlite3_step(self.observed) != c.SQLITE_DONE) return error.DuplicateRelativePath;
    }

    /// Retain an already validated size/mtime identity without copying its paths
    /// or derived metadata. The scan root is supplied once at publication.
    pub fn retainUnchanged(self: *IndexStage, relative_path: []const u8) !void {
        if (!try self.retainIdentity(relative_path, -1, 0)) return error.StageReadFailed;
    }

    /// Fuse the identity lookup and observation for the common unchanged case.
    pub fn retainIfUnchanged(self: *IndexStage, relative_path: []const u8, file_size: i64, mtime_ns: i64) !bool {
        if (self.old_count == 0) return false;
        return self.retainIdentity(relative_path, file_size, mtime_ns);
    }

    fn retainIdentity(self: *IndexStage, relative_path: []const u8, file_size: i64, mtime_ns: i64) !bool {
        _ = c.sqlite3_reset(self.retain);
        try bindText(self.retain, 1, relative_path);
        try bindInt64(self.retain, 2, file_size);
        try bindInt64(self.retain, 3, mtime_ns);
        const rc = c.sqlite3_step(self.retain);
        if (rc != c.SQLITE_DONE) return error.DuplicateRelativePath;
        return c.sqlite3_changes(self.handle) == 1;
    }

    pub fn publish(self: *IndexStage, cancel: ?*const std.atomic.Value(bool)) !void {
        return self.publishAtRoot(null, cancel);
    }

    pub fn publishAtRoot(self: *IndexStage, root: ?[]const u8, cancel: ?*const std.atomic.Value(bool)) !void {
        self.root = root; // Borrowed only for this synchronous publication call.
        defer self.root = null;
        _ = c.sqlite3_reset(self.lookup);
        _ = c.sqlite3_reset(self.insert);
        _ = c.sqlite3_reset(self.retain);
        _ = c.sqlite3_reset(self.observed);
        if (c.sqlite3_exec(self.handle, "COMMIT;", null, null, null) != c.SQLITE_OK) return error.StageWriteFailed;
        self.read = try prepareOn(self.handle, "SELECT path,relative_path,name,search_text,duration_ms,content_hash,file_size,mtime_ns,identity_kind,hash_algorithm,sha256,description,channels,sample_rate,bit_depth,encoding,limited,ucs_id FROM scanned ORDER BY relative_path");
        return applyFolderIndexRows(self.folder_id, &.{}, self, cancel);
    }

    /// A new path is a move only with a unique complete-content proof on both
    /// sides. Copies, pre-existing duplicate sources and cross-library moves
    /// deliberately receive fresh IDs. All changes share the publication WAL txn.
    fn publishMoves(self: *IndexStage, live: *c.sqlite3, cancel: ?*const std.atomic.Value(bool)) !void {
        if (self.old_count == 0) return;
        const probe = try prepareOn(self.handle, "SELECT EXISTS(SELECT 1 FROM old_files WHERE seen=0 AND sha256 IS NOT NULL) AND EXISTS(SELECT 1 FROM scanned s WHERE s.sha256 IS NOT NULL AND NOT EXISTS(SELECT 1 FROM old_files o WHERE o.relative_path=s.relative_path))");
        defer _ = c.sqlite3_finalize(probe);
        if (c.sqlite3_step(probe) != c.SQLITE_ROW) return error.StageReadFailed;
        const possible = c.sqlite3_column_int(probe, 0) != 0;
        _ = c.sqlite3_reset(probe);
        if (!possible) return;
        try self.ensureMoveIndexes();
        const moves = try prepareOn(self.handle, "SELECT o.file_id,s.relative_path,s.path,s.name,s.search_text,s.duration_ms,s.mtime_ns,s.content_hash,o.content_hash FROM old_files o JOIN scanned s ON s.sha256=o.sha256 AND s.file_size=o.file_size WHERE o.seen=0 AND o.sha256 IS NOT NULL AND NOT EXISTS(SELECT 1 FROM old_files p WHERE p.relative_path=s.relative_path) AND (SELECT COUNT(*) FROM old_files d WHERE d.sha256=o.sha256)=1 AND (SELECT COUNT(*) FROM scanned d WHERE d.sha256=s.sha256)=1 ORDER BY o.relative_path");
        defer _ = c.sqlite3_finalize(moves);
        const move = try prepareOn(live, "UPDATE files SET relative_path=?,path=?,name=?,search_text=?,duration_ms=?,mtime_ns=?,content_hash=? WHERE id=?");
        defer _ = c.sqlite3_finalize(move);
        const observed = try prepareOn(self.handle, "UPDATE old_files SET seen=4 WHERE file_id=?");
        defer _ = c.sqlite3_finalize(observed);
        while (true) {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            const rc = c.sqlite3_step(moves);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StageReadFailed;
            const id = c.sqlite3_column_int64(moves, 0);
            const mtime = c.sqlite3_column_int64(moves, 6);
            const hash = c.sqlite3_column_int64(moves, 7);
            const old_hash = c.sqlite3_column_int64(moves, 8);
            const tiers = try RetimedWaveforms.load(live, id, mtime, hash);
            defer if (tiers) |value| value.deinit();
            _ = c.sqlite3_reset(move);
            for (1..5) |i| try bindText(move, @intCast(i), columnSlice(moves, @intCast(i)));
            try bindInt(move, 5, c.sqlite3_column_int(moves, 5));
            try bindInt64(move, 6, mtime);
            try bindInt64(move, 7, hash);
            try bindInt64(move, 8, id);
            const moved = blk: {
                verified_move_id = id;
                defer verified_move_id = 0;
                break :blk c.sqlite3_step(move);
            };
            if (moved != c.SQLITE_DONE) return error.UpdateFailed;
            if (tiers) |value| try value.restore(live, id, mtime);
            try rebindAnalysisOn(live, id, old_hash, hash);
            _ = c.sqlite3_reset(observed);
            try bindInt64(observed, 1, id);
            if (c.sqlite3_step(observed) != c.SQLITE_DONE) return error.StageWriteFailed;
        }
    }

    pub fn hasMoveCandidate(self: *IndexStage, relative_path: []const u8, size: i64) !bool {
        if (self.old_count == 0) return false;
        if (try self.previous(relative_path) != null) return false;
        try self.ensureMoveIndexes();
        const stmt = self.move_candidate orelse blk: {
            const prepared = try prepareOn(self.handle, "SELECT EXISTS(SELECT 1 FROM old_files WHERE file_size=? AND sha256 IS NOT NULL)");
            self.move_candidate = prepared;
            break :blk prepared;
        };
        _ = c.sqlite3_reset(stmt);
        try bindInt64(stmt, 1, size);
        if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StageReadFailed;
        return c.sqlite3_column_int(stmt, 0) != 0;
    }

    fn ensureMoveIndexes(self: *IndexStage) !void {
        if (self.move_indexes_ready) return;
        try execOn(self.handle, "CREATE INDEX old_move_size ON old_files(file_size) WHERE sha256 IS NOT NULL; CREATE INDEX old_move_digest ON old_files(sha256) WHERE sha256 IS NOT NULL; CREATE INDEX new_move_digest ON scanned(sha256) WHERE sha256 IS NOT NULL;");
        self.move_indexes_ready = true;
    }

    fn publishRetained(self: *IndexStage, live: *c.sqlite3, cancel: ?*const std.atomic.Value(bool)) !void {
        const prefix = if (self.root) |root|
            try std.fmt.allocPrint(std.heap.c_allocator, "{s}{s}", .{ root, if (std.mem.endsWith(u8, root, "/") or std.mem.endsWith(u8, root, "\\")) "" else std.fs.path.sep_str })
        else
            null;
        defer if (prefix) |p| std.heap.c_allocator.free(p);
        if (prefix) |p| {
            // Skip per-row path updates when every staged row already has this root prefix.
            if (self.old_count == 0 or (self.uniform_prefix and self.observed_prefix != null and std.mem.eql(u8, self.observed_prefix.?, p))) return;
        } else {
            const has_retained = try prepareOn(self.handle, "SELECT EXISTS(SELECT 1 FROM old_files WHERE seen=1)");
            defer _ = c.sqlite3_finalize(has_retained);
            if (c.sqlite3_step(has_retained) != c.SQLITE_ROW) return error.StageReadFailed;
            if (c.sqlite3_column_int(has_retained, 0) != 0) return error.MissingScanRoot;
            return;
        }
        const retained = try prepareOn(self.handle, "SELECT file_id,relative_path FROM old_files WHERE seen=1 ORDER BY relative_path");
        defer _ = c.sqlite3_finalize(retained);
        const update = try prepareOn(live, "UPDATE files SET path=?1||?2 WHERE id=?3 AND path!=?1||?2");
        defer _ = c.sqlite3_finalize(update);
        try bindText(update, 1, prefix.?);
        while (true) {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            const rc = c.sqlite3_step(retained);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StageReadFailed;
            _ = c.sqlite3_reset(update);
            try bindText(update, 2, columnSlice(retained, 1));
            try bindInt64(update, 3, c.sqlite3_column_int64(retained, 0));
            if (c.sqlite3_step(update) != c.SQLITE_DONE) return error.UpdateFailed;
        }
    }

    fn removeMissing(self: *IndexStage, live: *c.sqlite3, cancel: ?*const std.atomic.Value(bool)) !void {
        const missing = try prepareOn(self.handle, "SELECT file_id FROM old_files WHERE seen=0 ORDER BY relative_path");
        defer _ = c.sqlite3_finalize(missing);
        const remove = try prepareOn(live, "DELETE FROM files WHERE id=?");
        defer _ = c.sqlite3_finalize(remove);
        while (true) {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            const rc = c.sqlite3_step(missing);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StageReadFailed;
            _ = c.sqlite3_reset(remove);
            try bindInt64(remove, 1, c.sqlite3_column_int64(missing, 0));
            if (c.sqlite3_step(remove) != c.SQLITE_DONE) return error.DeleteFailed;
        }
    }

    fn next(self: *IndexStage) !?ScannedFile {
        const stmt = self.read.?;
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.StageReadFailed;
        return .{ .path = columnSlice(stmt, 0), .relative_path = columnSlice(stmt, 1), .name = columnSlice(stmt, 2), .search_text = columnSlice(stmt, 3), .duration_ms = c.sqlite3_column_int(stmt, 4), .content_hash = c.sqlite3_column_int64(stmt, 5), .file_size = c.sqlite3_column_int64(stmt, 6), .mtime_ns = c.sqlite3_column_int64(stmt, 7), .identity_kind = std.enums.fromInt(file_identity.Kind, c.sqlite3_column_int(stmt, 8)) orelse return error.InvalidStoredIdentity, .hash_algorithm = std.enums.fromInt(file_identity.Algorithm, c.sqlite3_column_int(stmt, 9)) orelse return error.InvalidStoredIdentity, .sha256 = columnDigest(stmt, 10), .description = columnSlice(stmt, 11), .metadata = columnTechnical(stmt, 12), .ucs_id = if (c.sqlite3_column_type(stmt, 17) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int64(stmt, 17)) };
    }
};

fn bindOptionalDigest(stmt: *c.sqlite3_stmt, index: c_int, digest: ?[32]u8) !void {
    const rc = if (digest) |value| c.sqlite3_bind_blob(stmt, index, &value, value.len, ws_sqlite_transient()) else c.sqlite3_bind_null(stmt, index);
    if (rc != c.SQLITE_OK) return error.BindFailed;
}

fn bindTechnical(stmt: *c.sqlite3_stmt, first: c_int, metadata: ?Technical) !void {
    const values = if (metadata) |m| [_]?u32{ m.channels, m.sample_rate, m.bit_depth, m.encoding, @intFromBool(m.limited) } else [_]?u32{ null, null, null, null, null };
    for (values, 0..) |value, i| {
        const index = first + @as(c_int, @intCast(i));
        if (value) |n| try bindInt64(stmt, index, n) else if (c.sqlite3_bind_null(stmt, index) != c.SQLITE_OK) return error.BindFailed;
    }
}

fn columnTechnical(stmt: *c.sqlite3_stmt, first: c_int) ?Technical {
    if (c.sqlite3_column_type(stmt, first + 4) == c.SQLITE_NULL) return null;
    var values: [4]?u32 = undefined;
    for (&values, 0..) |*value, i| {
        const index = first + @as(c_int, @intCast(i));
        value.* = if (c.sqlite3_column_type(stmt, index) == c.SQLITE_NULL) null else @intCast(c.sqlite3_column_int64(stmt, index));
    }
    return .{ .channels = values[0], .sample_rate = values[1], .bit_depth = values[2], .encoding = values[3], .limited = c.sqlite3_column_int(stmt, first + 4) != 0 };
}

fn columnDigest(stmt: *c.sqlite3_stmt, index: c_int) ?[32]u8 {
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

fn rebindAnalysisOn(handle: *c.sqlite3, id: i64, old_hash: i64, hash: i64) !void {
    if (old_hash == hash) return;
    inline for (.{ "file_embeddings", "embedding_failures", "file_fingerprints", "fingerprint_failures" }) |table| {
        const stmt = try prepareOn(handle, "UPDATE " ++ table ++ " SET source_content_hash=? WHERE file_id=? AND source_content_hash=?");
        defer _ = c.sqlite3_finalize(stmt);
        try bindInt64(stmt, 1, hash);
        try bindInt64(stmt, 2, id);
        try bindInt64(stmt, 3, old_hash);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.UpdateFailed;
    }
}

// Retiming verified identical bytes requires changing WVT3's embedded identity
// and checksum as well as SQLite metadata. Corrupt/unsupported tiers regenerate.
const RetimedWaveforms = struct {
    universal: []u8,
    detailed: ?[]u8,
    hash: i64,
    size: i64,
    codec: i32,
    access: i64,

    fn load(handle: *c.sqlite3, id: i64, mtime: i64, hash: i64) !?RetimedWaveforms {
        const stmt = try prepareOn(handle, "SELECT universal_blob,detailed_blob,source_content_hash,source_file_size,codec_version,detailed_access_ns FROM waveform_tiers WHERE file_id=? AND (source_mtime_ns!=? OR source_content_hash!=?)");
        defer _ = c.sqlite3_finalize(stmt);
        try bindInt64(stmt, 1, id);
        try bindInt64(stmt, 2, mtime);
        try bindInt64(stmt, 3, hash);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const universal = (try retime(stmt, 0, mtime, hash)) orelse return null;
        errdefer std.heap.c_allocator.free(universal);
        return .{ .universal = universal, .detailed = try retime(stmt, 1, mtime, hash), .hash = hash, .size = c.sqlite3_column_int64(stmt, 3), .codec = c.sqlite3_column_int(stmt, 4), .access = c.sqlite3_column_int64(stmt, 5) };
    }

    fn retime(stmt: *c.sqlite3_stmt, column: c_int, mtime: i64, hash: i64) !?[]u8 {
        const waveform = @import("waveform.zig");
        const len = c.sqlite3_column_bytes(stmt, column);
        if (len <= 0 or len > 4 * 1024 * 1024) return null;
        const ptr = c.sqlite3_column_blob(stmt, column) orelse return null;
        const bytes = @as([*]const u8, @ptrCast(ptr))[0..@intCast(len)];
        const result = waveform.deserialize(std.heap.c_allocator, bytes) catch return null;
        defer result.deinit();
        result.source_mtime_ns = mtime;
        result.source_content_hash = hash;
        const output = try std.heap.c_allocator.alloc(u8, bytes.len);
        errdefer std.heap.c_allocator.free(output);
        _ = try waveform.serialize(result, if (column == 0) waveform.TIER_UNIVERSAL else waveform.TIER_DETAILED, output);
        return output;
    }

    fn restore(self: RetimedWaveforms, handle: *c.sqlite3, id: i64, mtime: i64) !void {
        const stmt = try prepareOn(handle, "INSERT INTO waveform_tiers(file_id,source_content_hash,source_file_size,source_mtime_ns,codec_version,universal_blob,universal_bytes,detailed_blob,detailed_bytes,detailed_access_ns) VALUES(?,?,?,?,?,?,?,?,?,?)");
        defer _ = c.sqlite3_finalize(stmt);
        try bindInt64(stmt, 1, id);
        try bindInt64(stmt, 2, self.hash);
        try bindInt64(stmt, 3, self.size);
        try bindInt64(stmt, 4, mtime);
        try bindInt(stmt, 5, self.codec);
        if (c.sqlite3_bind_blob(stmt, 6, self.universal.ptr, @intCast(self.universal.len), ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
        try bindInt64(stmt, 7, @intCast(self.universal.len));
        if (self.detailed) |blob| {
            if (c.sqlite3_bind_blob(stmt, 8, blob.ptr, @intCast(blob.len), ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
        } else if (c.sqlite3_bind_null(stmt, 8) != c.SQLITE_OK) return error.BindFailed;
        try bindInt64(stmt, 9, if (self.detailed) |blob| @intCast(blob.len) else 0);
        try bindInt64(stmt, 10, self.access);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StepFailed;
    }

    fn deinit(self: RetimedWaveforms) void {
        std.heap.c_allocator.free(self.universal);
        if (self.detailed) |blob| std.heap.c_allocator.free(blob);
    }
};

fn columnSlice(stmt: *c.sqlite3_stmt, column: c_int) []const u8 {
    const ptr = c.sqlite3_column_text(stmt, column) orelse return "";
    return ptr[0..@intCast(c.sqlite3_column_bytes(stmt, column))];
}

pub fn applyFolderIndex(folder_id: i32, files: []const ScannedFile) !void {
    return applyFolderIndexCancellable(folder_id, files, null);
}

pub fn applyFolderIndexCancellable(folder_id: i32, files: []const ScannedFile, cancel: ?*const std.atomic.Value(bool)) !void {
    return applyFolderIndexRows(folder_id, files, null, cancel);
}

fn applyFolderIndexRows(folder_id: i32, files: []const ScannedFile, stage: ?*IndexStage, cancel: ?*const std.atomic.Value(bool)) !void {
    index_connection_mutex.lock();
    defer index_connection_mutex.unlock();
    const live = try IndexConnection.init();
    defer live.deinit();
    const h = live.handle;
    // WAL readers keep using the last committed catalog throughout publication.
    // ponytail: global revision rejects competing scans instead of losing updates;
    // use per-folder revisions if parallel folder publication becomes important.
    try execOn(h, "BEGIN IMMEDIATE;");
    errdefer execOn(h, "ROLLBACK;") catch {};
    if (stage) |s| if (!std.meta.eql(s.revision, try catalogRevisionOn(h, live.serial))) return error.IndexSnapshotChanged;
    const seen = if (stage == null) blk: {
        try execOn(h, "CREATE TEMP TABLE ws_seen(relative_path TEXT PRIMARY KEY) WITHOUT ROWID;");
        break :blk try prepareOn(h, "INSERT INTO ws_seen(relative_path) VALUES(?)");
    } else null;
    defer if (seen) |stmt| {
        _ = c.sqlite3_finalize(stmt);
    };
    if (stage) |s| {
        try s.publishMoves(h, cancel);
        try s.publishRetained(h, cancel);
    }
    const lookup = try prepareOn(h, "SELECT id,file_size,mtime_ns,path,content_hash FROM files WHERE folder_id=? AND relative_path=?");
    defer _ = c.sqlite3_finalize(lookup);
    const insert = try prepareOn(h, "INSERT INTO files(folder_id,path,relative_path,name,search_text,duration_ms,content_hash,file_size,mtime_ns,identity_kind,hash_algorithm,ucs_id,description) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)");
    defer _ = c.sqlite3_finalize(insert);
    const update_changed = try prepareOn(h, "UPDATE files SET path=?,name=?,search_text=?,duration_ms=?,content_hash=?,file_size=?,mtime_ns=?,waveform=NULL WHERE id=?");
    defer _ = c.sqlite3_finalize(update_changed);
    const update_preserving_waveform = try prepareOn(h, "UPDATE files SET path=?,name=?,search_text=?,duration_ms=?,content_hash=?,file_size=?,mtime_ns=? WHERE id=?");
    defer _ = c.sqlite3_finalize(update_preserving_waveform);
    const update_path = try prepareOn(h, "UPDATE files SET path=? WHERE id=?");
    defer _ = c.sqlite3_finalize(update_path);
    const update_category = try prepareOn(h, "UPDATE files SET ucs_id=?1 WHERE id=?2 AND ucs_id IS NOT ?1");
    defer _ = c.sqlite3_finalize(update_category);
    const update_description = try prepareOn(h, "UPDATE files SET description=? WHERE id=? AND description!=?");
    defer _ = c.sqlite3_finalize(update_description);
    const update_metadata = try prepareOn(h, "INSERT INTO file_audio_metadata(file_id,channels,sample_rate,bit_depth,encoding,limited,extraction_version) VALUES(?,?,?,?,?,?," ++ METADATA_EXTRACTION_VERSION ++ ") ON CONFLICT(file_id) DO UPDATE SET channels=excluded.channels,sample_rate=excluded.sample_rate,bit_depth=excluded.bit_depth,encoding=excluded.encoding,limited=excluded.limited,extraction_version=" ++ METADATA_EXTRACTION_VERSION);
    defer _ = c.sqlite3_finalize(update_metadata);
    const update_identity = try prepareOn(h, "UPDATE files SET identity_kind=?1,hash_algorithm=?2 WHERE id=?3 AND (identity_kind!=?1 OR hash_algorithm!=?2)");
    defer _ = c.sqlite3_finalize(update_identity);
    const save_move_digest = try prepareOn(h, "INSERT INTO file_move_identities(file_id,sha256) VALUES(?,?) ON CONFLICT(file_id) DO UPDATE SET sha256=excluded.sha256");
    defer _ = c.sqlite3_finalize(save_move_digest);
    const invalidate_embeddings = try prepareOn(h, "DELETE FROM file_embeddings WHERE file_id=?");
    defer _ = c.sqlite3_finalize(invalidate_embeddings);
    const invalidate_failures = try prepareOn(h, "DELETE FROM embedding_failures WHERE file_id=?");
    defer _ = c.sqlite3_finalize(invalidate_failures);
    const invalidate_fingerprints = try prepareOn(h, "DELETE FROM file_fingerprints WHERE file_id=?");
    defer _ = c.sqlite3_finalize(invalidate_fingerprints);
    const invalidate_fingerprint_failures = try prepareOn(h, "DELETE FROM fingerprint_failures WHERE file_id=?");
    defer _ = c.sqlite3_finalize(invalidate_fingerprint_failures);

    var file_index: usize = 0;
    while (true) {
        const file = if (stage) |s| (try s.next()) orelse break else if (file_index < files.len) files[file_index] else break;
        file_index += 1;
        if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
        if (seen) |stmt| {
            _ = c.sqlite3_reset(stmt);
            try bindText(stmt, 1, file.relative_path);
            if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.DuplicateRelativePath;
        }

        _ = c.sqlite3_reset(lookup);
        _ = c.sqlite3_clear_bindings(lookup);
        try bindInt(lookup, 1, folder_id);
        try bindText(lookup, 2, file.relative_path);
        const lookup_rc = c.sqlite3_step(lookup);
        var published_id: i64 = 0;
        var is_new = false;
        const category = file.ucs_id orelse ucs.fromFilename(file.name);
        if (lookup_rc == c.SQLITE_ROW) {
            const id = c.sqlite3_column_int64(lookup, 0);
            published_id = id;
            const old_size = c.sqlite3_column_int64(lookup, 1);
            const old_mtime = c.sqlite3_column_int64(lookup, 2);
            const old_hash = c.sqlite3_column_int64(lookup, 4);
            const hash_matches = file.content_hash == 0 or old_hash == 0 or old_hash == file.content_hash;
            const unchanged = old_size == file.file_size and old_mtime == file.mtime_ns and hash_matches;
            const legacy_unchanged = old_size < 0 and old_hash != 0 and old_hash == file.content_hash;
            const old_path_ptr = c.sqlite3_column_text(lookup, 3);
            const old_path = if (old_path_ptr) |p| p[0..@intCast(c.sqlite3_column_bytes(lookup, 3))] else "";

            const target = if (unchanged and !std.mem.eql(u8, old_path, file.path))
                update_path
            else if (legacy_unchanged)
                update_preserving_waveform
            else if (!unchanged)
                update_changed
            else
                null;
            if (target) |stmt| {
                _ = c.sqlite3_reset(stmt);
                _ = c.sqlite3_clear_bindings(stmt);
                try bindText(stmt, 1, file.path);
                if (stmt == update_changed or stmt == update_preserving_waveform) {
                    try bindText(stmt, 2, file.name);
                    try bindText(stmt, 3, file.search_text);
                    try bindInt(stmt, 4, file.duration_ms);
                    try bindInt64(stmt, 5, file.content_hash);
                    try bindInt64(stmt, 6, file.file_size);
                    try bindInt64(stmt, 7, file.mtime_ns);
                    try bindInt64(stmt, 8, id);
                } else try bindInt64(stmt, 2, id);
                if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.UpdateFailed;
                if (stmt == update_changed) {
                    _ = c.sqlite3_reset(invalidate_embeddings);
                    _ = c.sqlite3_clear_bindings(invalidate_embeddings);
                    try bindInt64(invalidate_embeddings, 1, id);
                    if (c.sqlite3_step(invalidate_embeddings) != c.SQLITE_DONE) return error.DeleteFailed;
                    _ = c.sqlite3_reset(invalidate_failures);
                    _ = c.sqlite3_clear_bindings(invalidate_failures);
                    try bindInt64(invalidate_failures, 1, id);
                    if (c.sqlite3_step(invalidate_failures) != c.SQLITE_DONE) return error.DeleteFailed;
                    _ = c.sqlite3_reset(invalidate_fingerprints);
                    _ = c.sqlite3_clear_bindings(invalidate_fingerprints);
                    try bindInt64(invalidate_fingerprints, 1, id);
                    if (c.sqlite3_step(invalidate_fingerprints) != c.SQLITE_DONE) return error.DeleteFailed;
                    _ = c.sqlite3_reset(invalidate_fingerprint_failures);
                    _ = c.sqlite3_clear_bindings(invalidate_fingerprint_failures);
                    try bindInt64(invalidate_fingerprint_failures, 1, id);
                    if (c.sqlite3_step(invalidate_fingerprint_failures) != c.SQLITE_DONE) return error.DeleteFailed;
                }
            }
        } else if (lookup_rc == c.SQLITE_DONE) {
            _ = c.sqlite3_reset(insert);
            _ = c.sqlite3_clear_bindings(insert);
            try bindInt(insert, 1, folder_id);
            try bindText(insert, 2, file.path);
            try bindText(insert, 3, file.relative_path);
            try bindText(insert, 4, file.name);
            try bindText(insert, 5, file.search_text);
            try bindInt(insert, 6, file.duration_ms);
            try bindInt64(insert, 7, file.content_hash);
            try bindInt64(insert, 8, file.file_size);
            try bindInt64(insert, 9, file.mtime_ns);
            try bindInt(insert, 10, @intCast(@backingInt(file.identity_kind)));
            try bindInt(insert, 11, @intCast(@backingInt(file.hash_algorithm)));
            if (category) |cat| try bindInt64(insert, 12, cat) else if (c.sqlite3_bind_null(insert, 12) != c.SQLITE_OK) return error.BindFailed;
            try bindText(insert, 13, file.description);
            if (c.sqlite3_step(insert) != c.SQLITE_DONE) return error.InsertFailed;
            published_id = c.sqlite3_last_insert_rowid(h);
            is_new = true;
        } else return error.StepFailed;
        if (!is_new) {
            _ = c.sqlite3_reset(update_identity);
            try bindInt(update_identity, 1, @intCast(@backingInt(file.identity_kind)));
            try bindInt(update_identity, 2, @intCast(@backingInt(file.hash_algorithm)));
            try bindInt64(update_identity, 3, published_id);
            if (c.sqlite3_step(update_identity) != c.SQLITE_DONE) return error.UpdateFailed;
            _ = c.sqlite3_reset(update_category);
            if (category) |cat| try bindInt64(update_category, 1, cat) else if (c.sqlite3_bind_null(update_category, 1) != c.SQLITE_OK) return error.BindFailed;
            try bindInt64(update_category, 2, published_id);
            if (c.sqlite3_step(update_category) != c.SQLITE_DONE) return error.UpdateFailed;
            _ = c.sqlite3_reset(update_description);
            try bindText(update_description, 1, file.description);
            try bindInt64(update_description, 2, published_id);
            try bindText(update_description, 3, file.description);
            if (c.sqlite3_step(update_description) != c.SQLITE_DONE) return error.UpdateFailed;
        }
        if (file.sha256) |digest| {
            _ = c.sqlite3_reset(save_move_digest);
            try bindInt64(save_move_digest, 1, published_id);
            try bindOptionalDigest(save_move_digest, 2, digest);
            if (c.sqlite3_step(save_move_digest) != c.SQLITE_DONE) return error.StepFailed;
        }
        if (file.metadata != null) {
            _ = c.sqlite3_reset(update_metadata);
            try bindInt64(update_metadata, 1, published_id);
            try bindTechnical(update_metadata, 2, file.metadata);
            if (c.sqlite3_step(update_metadata) != c.SQLITE_DONE) return error.UpdateFailed;
        }
    }

    if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
    if (stage) |s| {
        try s.removeMissing(h, cancel);
    } else {
        const remove = try prepareOn(h, "DELETE FROM files WHERE folder_id=? AND NOT EXISTS (SELECT 1 FROM ws_seen WHERE ws_seen.relative_path=files.relative_path)");
        defer _ = c.sqlite3_finalize(remove);
        try bindInt(remove, 1, folder_id);
        if (c.sqlite3_step(remove) != c.SQLITE_DONE) return error.DeleteFailed;
    }
    if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
    try execOn(h, "COMMIT;");
}

/// Rows carrying every `tag:` name. ASCII case is ignored, matching SQLite
/// `lower`; user tags are few, so the grouped subquery runs once.
pub fn tagClause(comptime id: []const u8, comptime list_param: []const u8, comptime count_param: []const u8) []const u8 {
    return " AND " ++ id ++ " IN (SELECT s.file_id FROM user_tags t JOIN user_sources s ON s.id=t.source_id WHERE s.file_id IS NOT NULL AND instr(?" ++ list_param ++ ",char(31)||lower(t.name)||char(31))>0 GROUP BY s.file_id HAVING COUNT(DISTINCT lower(t.name))=?" ++ count_param ++ ")";
}

pub fn bindTags(stmt: *c.sqlite3_stmt, list_index: c_int, count_index: c_int, filter: vector.Filter) !void {
    const tags = filter.tags orelse return;
    try bindText(stmt, list_index, tags);
    try bindInt(stmt, count_index, @intCast(filter.tag_count));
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
    const has_filter = filter.hasAny();
    const meta_clause = if (filter.hasAudioMeta()) " AND EXISTS(SELECT 1 FROM file_audio_metadata m WHERE m.file_id=files.id AND (?7 IS NULL OR m.channels=?7) AND (?8 IS NULL OR m.sample_rate=?8) AND (?9 IS NULL OR m.bit_depth=?9))" else "";
    const fmt_clause = if (filter.format_ext != null) " AND lower(substr(name,-length(?10)))=?10" else "";
    const tag_clause = if (filter.tags != null) comptime tagClause("id", "11", "12") else "";
    var filter_buf: [1024]u8 = undefined;
    const predicate = if (has_filter)
        try std.fmt.bufPrint(&filter_buf, " AND rowid IN (SELECT id FROM files WHERE (?2 IS NULL OR folder_id=?2) AND duration_ms>=?3 AND (?4=0 OR duration_ms<=?4) AND (?5 IS NULL OR ucs_id=?5){s}{s}{s})", .{ meta_clause, fmt_clause, tag_clause })
    else
        "";
    var sql_buf: [1536]u8 = undefined;
    const trigram = comptime std.mem.eql(u8, table, "files_trigram");
    const order = if (trigram) " ORDER BY rank,rowid LIMIT ?6" else " ORDER BY rank";
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT rowid,rank FROM {s} WHERE {s} MATCH ?1{s}{s}", .{ table, table, predicate, order }, 0);
    const stmt = try prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindText(stmt, 1, query);
    if (has_filter) {
        try bindOptionalInt(stmt, 2, filter.folder_id);
        try bindInt(stmt, 3, filter.min_duration_ms);
        try bindInt(stmt, 4, filter.max_duration_ms);
        try bindOptionalInt(stmt, 5, if (filter.category) |value| @intCast(value) else null);
        if (filter.hasAudioMeta()) {
            try bindOptionalInt(stmt, 7, if (filter.channels) |v| @intCast(v) else null);
            try bindOptionalInt(stmt, 8, if (filter.sample_rate) |v| @intCast(v) else null);
            try bindOptionalInt(stmt, 9, if (filter.bit_depth) |v| @intCast(v) else null);
        }
        if (filter.format_ext) |ext| try bindText(stmt, 10, ext);
        try bindTags(stmt, 11, 12, filter);
    }
    if (trigram) try bindInt64(stmt, 6, @intCast(limit));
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

    var chunk_rows: [CHUNK]Candidate = undefined;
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
    const meta_clause = if (filter.hasAudioMeta()) " AND EXISTS(SELECT 1 FROM file_audio_metadata m WHERE m.file_id=f.id AND (?10 IS NULL OR m.channels=?10) AND (?11 IS NULL OR m.sample_rate=?11) AND (?12 IS NULL OR m.bit_depth=?12))" else "";
    const fmt_clause = if (filter.format_ext != null) " AND lower(substr(f.name,-length(?13)))=?13" else "";
    const tag_clause = if (filter.tags != null) comptime tagClause("f.id", "14", "15") else "";
    var sql_buf: [1280]u8 = undefined;
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT f.id,f.folder_id,f.path,f.name,f.duration_ms,f.content_hash,f.search_text,0.0 FROM files f NOT INDEXED WHERE f.id IN (SELECT file_id FROM file_search_keys WHERE name_key=?1 UNION SELECT file_id FROM file_search_keys WHERE stem_key=?2) AND (?3 IS NULL OR f.folder_id=?4) AND f.duration_ms>=?5 AND (?6=0 OR f.duration_ms<=?7) AND (?8 IS NULL OR f.ucs_id=?8){s}{s}{s} ORDER BY f.id LIMIT ?9", .{ meta_clause, fmt_clause, tag_clause }, 0);
    const stmt = try prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindText(stmt, 1, key);
    try bindText(stmt, 2, key);
    try bindOptionalInt(stmt, 3, filter.folder_id);
    try bindOptionalInt(stmt, 4, filter.folder_id);
    try bindInt(stmt, 5, filter.min_duration_ms);
    try bindInt(stmt, 6, filter.max_duration_ms);
    try bindInt(stmt, 7, filter.max_duration_ms);
    try bindOptionalInt(stmt, 8, if (filter.category) |value| @intCast(value) else null);
    try bindInt(stmt, 9, @intCast(limit));
    if (filter.hasAudioMeta()) {
        try bindOptionalInt(stmt, 10, if (filter.channels) |v| @intCast(v) else null);
        try bindOptionalInt(stmt, 11, if (filter.sample_rate) |v| @intCast(v) else null);
        try bindOptionalInt(stmt, 12, if (filter.bit_depth) |v| @intCast(v) else null);
    }
    if (filter.format_ext) |ext| try bindText(stmt, 13, ext);
    try bindTags(stmt, 14, 15, filter);
    return collectCandidates(allocator, stmt, limit);
}

// ponytail: rare short typos use at most 64 same-initial vocabulary terms;
// a dedicated edit-distance index is warranted only by real missed-query data.
pub fn shortTypoTerms(allocator: std.mem.Allocator, token: []const u8) ![][]u8 {
    var terms: std.ArrayList([]u8) = .empty;
    errdefer {
        for (terms.items) |term| allocator.free(term);
        terms.deinit(allocator);
    }
    if (token.len < 2 or token.len > 24 or !std.ascii.isAlphabetic(token[0]) or token[0] >= 127) return terms.toOwnedSlice(allocator);
    const reader = try LexicalReader.acquire();
    defer reader.release();
    const stmt = try prepareOn(reader.handle, "SELECT term FROM files_vocab WHERE term>=? AND term<? AND length(term) BETWEEN ? AND ? ORDER BY doc DESC,term LIMIT 64");
    defer _ = c.sqlite3_finalize(stmt);
    const next = [_]u8{token[0] + 1};
    try bindText(stmt, 1, token[0..1]);
    try bindText(stmt, 2, &next);
    try bindInt(stmt, 3, @intCast(token.len - 1));
    try bindInt(stmt, 4, @intCast(token.len + 1));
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
    const meta_clause = if (filter.hasAudioMeta()) " AND EXISTS(SELECT 1 FROM file_audio_metadata m WHERE m.file_id=files.id AND (?6 IS NULL OR m.channels=?6) AND (?7 IS NULL OR m.sample_rate=?7) AND (?8 IS NULL OR m.bit_depth=?8))" else "";
    const fmt_clause = if (filter.format_ext != null) " AND lower(substr(name,-length(?9)))=?9" else "";
    const tag_clause = if (filter.tags != null) comptime tagClause("id", "10", "11") else "";
    var sql_buf: [1024]u8 = undefined;
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0.0 FROM files WHERE (?1 IS NULL OR folder_id=?1) AND duration_ms>=?2 AND (?3=0 OR duration_ms<=?3) AND (?4 IS NULL OR ucs_id=?4){s}{s}{s} ORDER BY name COLLATE NOCASE,id LIMIT ?5", .{ meta_clause, fmt_clause, tag_clause }, 0);
    const stmt = try prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try bindOptionalInt(stmt, 1, filter.folder_id);
    try bindInt(stmt, 2, filter.min_duration_ms);
    try bindInt(stmt, 3, filter.max_duration_ms);
    try bindOptionalInt(stmt, 4, if (filter.category) |value| @intCast(value) else null);
    try bindInt64(stmt, 5, @intCast(limit));
    if (filter.hasAudioMeta()) {
        try bindOptionalInt(stmt, 6, if (filter.channels) |v| @intCast(v) else null);
        try bindOptionalInt(stmt, 7, if (filter.sample_rate) |v| @intCast(v) else null);
        try bindOptionalInt(stmt, 8, if (filter.bit_depth) |v| @intCast(v) else null);
    }
    if (filter.format_ext) |ext| try bindText(stmt, 9, ext);
    try bindTags(stmt, 10, 11, filter);
    return collectCandidates(allocator, stmt, limit);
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
    var rows: std.ArrayList(Candidate) = .empty;
    errdefer rows.deinit(allocator);
    while (rows.items.len < limit) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        try rows.append(allocator, try candidateAt(stmt));
    }
    return rows.toOwnedSlice(allocator);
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
    const stmt = try prepareLocked(if (path != null) "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0 FROM files WHERE path=?" else "SELECT id,folder_id,path,name,duration_ms,content_hash,search_text,0 FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(stmt);
    if (path) |value| try bindText(stmt, 1, value) else try bindInt(stmt, 1, id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    if (c.sqlite3_column_bytes(stmt, 2) >= @sizeOf(@FieldType(Candidate, "path")) or c.sqlite3_column_bytes(stmt, 3) >= @sizeOf(@FieldType(Candidate, "name"))) return error.ResultPathTooLong;
    return try candidateAt(stmt);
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
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    var file = try file_identity.Source.init(threaded.io(), source.path, source.identity);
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
    const stmt = try prepareLocked("SELECT ucs_id FROM files WHERE id=? AND ucs_id IS NOT NULL");
    defer _ = c.sqlite3_finalize(stmt);
    try bindInt(stmt, 1, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return try categoryValue(@intCast(c.sqlite3_column_int64(stmt, 0)), 1);
}

pub fn fileMetadata(file_id: i32) !?@import("types.zig").WSFileMetadata {
    lock();
    defer mutex.unlock();
    const stmt = try prepareLocked("SELECT f.content_hash,f.file_size,f.mtime_ns,m.channels,m.sample_rate,m.bit_depth,m.encoding,m.limited FROM files f JOIN file_audio_metadata m ON m.file_id=f.id WHERE f.id=?");
    defer _ = c.sqlite3_finalize(stmt);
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
    const stmt = try prepareLocked("SELECT content_hash,file_size,mtime_ns,identity_kind,hash_algorithm FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(stmt);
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
    var threaded: std.Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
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

pub fn validateRestoreSchema(handle: *c.sqlite3, version: i32, canonical: bool) !void {
    const table_sql: [*:0]const u8 = switch (version) {
        3 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='files'",
        4 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram')",
        5 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state')",
        6 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures')",
        7 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures')",
        8 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state')",
        9 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses')",
        10 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures')",
        11 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8')",
        12 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8','file_search_keys','files_vocab','catalog_stats','fingerprint_df')",
        13, 14, 15, 16, 17, 18 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8','file_search_keys','files_vocab','catalog_stats','fingerprint_df','pending_embeddings','pending_fingerprints')",
        19, 20 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8','file_search_keys','files_vocab','catalog_stats','fingerprint_df','pending_embeddings','pending_fingerprints','semantic_sq8_blocks','semantic_sq8_dirty')",
        else => return error.UnsupportedSchemaVersion,
    };
    const expected_tables: c_int = switch (version) {
        3 => 1,
        4 => 3,
        5 => 6,
        6 => 7,
        7 => 11,
        8 => 14,
        9 => 15,
        10 => 18,
        11 => 19,
        12 => 23,
        13, 14, 15, 16, 17, 18 => 25,
        19, 20 => 27,
        else => unreachable,
    };
    var tables: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, table_sql, -1, &tables, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
    defer _ = c.sqlite3_finalize(tables);
    if (c.sqlite3_step(tables) != c.SQLITE_ROW or c.sqlite3_column_int(tables, 0) != expected_tables) return error.InvalidBackupSchema;
    const file_contract = if (version == 3)
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform FROM files LIMIT 0"
    else if (version >= 16)
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform,file_size,mtime_ns,identity_kind,hash_algorithm,description FROM files LIMIT 0"
    else if (version >= 14)
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform,file_size,mtime_ns,identity_kind,hash_algorithm FROM files LIMIT 0"
    else
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform,file_size,mtime_ns FROM files LIMIT 0";
    var contract: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, file_contract, -1, &contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
    _ = c.sqlite3_finalize(contract);
    if (version >= 18) {
        const user_sources = try prepareOn(handle, "SELECT id,file_id,path,file_size,mtime_ns,content_hash,identity_kind,hash_algorithm,sha256,favourite FROM user_sources LIMIT 0");
        defer _ = c.sqlite3_finalize(user_sources);
        const tags = try prepareOn(handle, "SELECT source_id,name FROM user_tags LIMIT 0");
        defer _ = c.sqlite3_finalize(tags);
        const members = try prepareOn(handle, "SELECT source_id,name,start_ms,end_ms FROM user_collections LIMIT 0");
        defer _ = c.sqlite3_finalize(members);
        const state = try prepareOn(handle, "SELECT legacy_seeded FROM user_selects_state WHERE singleton=1");
        defer _ = c.sqlite3_finalize(state);
        if (c.sqlite3_step(state) != c.SQLITE_ROW) return error.InvalidBackupSchema;
    }
    if (version >= 17) {
        const category = try prepareOn(handle, "SELECT ucs_id FROM files LIMIT 0");
        defer _ = c.sqlite3_finalize(category);
        const extraction = try prepareOn(handle, "SELECT extraction_version FROM file_audio_metadata LIMIT 0");
        defer _ = c.sqlite3_finalize(extraction);
    }
    if (version >= 16) {
        const metadata = try prepareOn(handle, "SELECT file_id,channels,sample_rate,bit_depth,encoding,limited FROM file_audio_metadata LIMIT 0");
        defer _ = c.sqlite3_finalize(metadata);
        const descriptions = try prepareOn(handle, "SELECT description FROM files_fts LIMIT 0");
        defer _ = c.sqlite3_finalize(descriptions);
        const valid = try prepareOn(handle, metadata_schema.check);
        defer _ = c.sqlite3_finalize(valid);
        if (c.sqlite3_step(valid) != c.SQLITE_ROW or c.sqlite3_column_int64(valid, 0) != 0) return error.InvalidBackupSchema;
        const triggers = try prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('audio_metadata_source_au','audio_description_au')");
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 2) return error.InvalidBackupSchema;
    }
    if (version >= 15) {
        const proofs = try prepareOn(handle, "SELECT file_id,sha256 FROM file_move_identities LIMIT 0");
        defer _ = c.sqlite3_finalize(proofs);
        const valid = try prepareOn(handle, move_schema.check);
        defer _ = c.sqlite3_finalize(valid);
        if (c.sqlite3_step(valid) != c.SQLITE_ROW or c.sqlite3_column_int64(valid, 0) != 0) return error.InvalidBackupSchema;
        const trigger = try prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE name='file_move_identity_source_au' AND type='trigger'");
        defer _ = c.sqlite3_finalize(trigger);
        if (c.sqlite3_step(trigger) != c.SQLITE_ROW or c.sqlite3_column_int(trigger, 0) != 1) return error.InvalidBackupSchema;
    }
    if (version >= 14) {
        const storage = try prepareOn(handle, "SELECT storage_version FROM file_fingerprints LIMIT 0");
        defer _ = c.sqlite3_finalize(storage);
        const objects = try prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('idx_fingerprint_storage_pending','file_identity_au','file_identity_source_au')");
        defer _ = c.sqlite3_finalize(objects);
        if (c.sqlite3_step(objects) != c.SQLITE_ROW or c.sqlite3_column_int(objects, 0) != 3) return error.InvalidBackupSchema;
    }
    if (version >= 4) {
        var triggers: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('files_ai','files_ad','files_au')", -1, &triggers, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 3) return error.InvalidBackupSchema;
    }
    if (version >= 5) {
        var semantic: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM semantic_state WHERE singleton=1", -1, &semantic, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(semantic);
        if (c.sqlite3_step(semantic) != c.SQLITE_ROW or c.sqlite3_column_int(semantic, 0) != 1) return error.InvalidBackupSchema;
        var semantic_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT m.id,m.model_key,m.dimension,m.vector_format,e.model_id,e.file_id,e.source_content_hash,e.vector,s.active_model_id,s.generation FROM embedding_models m LEFT JOIN file_embeddings e ON e.model_id=m.id JOIN semantic_state s ON s.singleton=1 LIMIT 0", -1, &semantic_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(semantic_contract);
    }
    if (version >= 7) {
        var fingerprint_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT a.algorithm_key,p.algorithm_id,p.file_id,p.source_content_hash,p.token_count,p.landmarks,x.token_hash FROM fingerprint_algorithms a LEFT JOIN file_fingerprints p ON p.algorithm_id=a.id LEFT JOIN fingerprint_postings x ON x.algorithm_id=p.algorithm_id AND x.file_id=p.file_id LIMIT 0", -1, &fingerprint_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(fingerprint_contract);
    }
    if (version >= 8) {
        var acoustic_triggers: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('acoustic_edges_ai','acoustic_edges_ad')", -1, &acoustic_triggers, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(acoustic_triggers);
        if (c.sqlite3_step(acoustic_triggers) != c.SQLITE_ROW or c.sqlite3_column_int(acoustic_triggers, 0) != 2) return error.InvalidBackupSchema;
        var group_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT e.file_id_a,e.file_id_b,e.score_ppm,e.aligned,g.group_id,g.member_count,g.confidence_ppm,s.dirty FROM acoustic_edges e LEFT JOIN acoustic_groups g ON g.algorithm_id=e.algorithm_id LEFT JOIN acoustic_group_state s ON s.algorithm_id=e.algorithm_id LIMIT 0", -1, &group_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(group_contract);
    }
    if (version >= 9) {
        var waveform_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT a.file_id,a.blob FROM waveform_analyses a JOIN files f ON f.id=a.file_id LIMIT 0", -1, &waveform_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(waveform_contract);
        var waveform_trigger: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='waveform_analysis_source_changed'", -1, &waveform_trigger, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(waveform_trigger);
        if (c.sqlite3_step(waveform_trigger) != c.SQLITE_ROW or c.sqlite3_column_int(waveform_trigger, 0) != 1) return error.InvalidBackupSchema;
    }
    if (version >= 10) {
        var tier_contract: ?*c.sqlite3_stmt = null;
        const tier_contract_sql: [*:0]const u8 = if (canonical)
            "SELECT w.file_id,w.source_content_hash,w.source_file_size,w.source_mtime_ns,w.codec_version,w.universal_blob,w.universal_bytes,w.detailed_blob,w.detailed_bytes,w.detailed_access_ns,s.detailed_budget_bytes,s.universal_cursor_file_id,s.universal_scan_complete,s.waveform_claimed_file_id,s.waveform_claim_token,s.waveform_claim_until_ns FROM waveform_tiers w CROSS JOIN waveform_cache_state s WHERE s.singleton=1 LIMIT 0"
        else
            "SELECT w.file_id,w.source_content_hash,w.source_file_size,w.source_mtime_ns,w.codec_version,w.universal_blob,w.universal_bytes,w.detailed_blob,w.detailed_bytes,w.detailed_access_ns,s.detailed_budget_bytes FROM waveform_tiers w CROSS JOIN waveform_cache_state s WHERE s.singleton=1 LIMIT 0";
        if (c.sqlite3_prepare_v2(handle, tier_contract_sql, -1, &tier_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(tier_contract);
        var state: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM waveform_cache_state WHERE singleton=1", -1, &state, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(state);
        if (c.sqlite3_step(state) != c.SQLITE_ROW or c.sqlite3_column_int(state, 0) != 1) return error.InvalidBackupSchema;
        if (canonical) {
            var failure_contract: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(handle, "SELECT file_id,source_content_hash,source_file_size,source_mtime_ns,permanent,attempt_count,retry_after_ns,detail FROM waveform_failures LIMIT 0", -1, &failure_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
            _ = c.sqlite3_finalize(failure_contract);
            var waveform_triggers: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('waveform_files_ai','waveform_tier_rescan_au','waveform_claim_source_changed','waveform_claim_file_ad')", -1, &waveform_triggers, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
            defer _ = c.sqlite3_finalize(waveform_triggers);
            if (c.sqlite3_step(waveform_triggers) != c.SQLITE_ROW or c.sqlite3_column_int(waveform_triggers, 0) != 4) return error.InvalidBackupSchema;
        }
    }
    if (version >= 11) {
        const sq8_contract = prepareOn(handle, "SELECT model_id,file_id,source_content_hash,code FROM semantic_sq8 LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(sq8_contract);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('file_embeddings_sq8_ai','file_embeddings_sq8_au')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 2) return error.InvalidBackupSchema;
    }
    if (version >= 12) {
        const optimization_contract = prepareOn(handle, "SELECT k.name_key,k.stem_key,c.generation,c.file_count,c.universal_count,c.detailed_count,c.universal_bytes,c.detailed_bytes,c.waveform_failure_count,c.waveform_terminal_count,m.embedded_count,m.failed_count,m.quantized_count,a.document_count,a.failed_count FROM file_search_keys k,catalog_stats c,embedding_models m,fingerprint_algorithms a LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(optimization_contract);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('search_keys_ai','search_keys_au','catalog_files_ai','catalog_files_ad','catalog_files_au','catalog_source_bu','stats_waveform_ai','stats_waveform_ad','stats_waveform_au','stats_waveform_fail_ai','stats_waveform_fail_ad','stats_waveform_fail_au','stats_embedding_ai','stats_embedding_ad','stats_embedding_fail_ai','stats_embedding_fail_ad','stats_sq8_ai','stats_sq8_ad','stats_fingerprint_ai','stats_fingerprint_ad','stats_fingerprint_fail_ai','stats_fingerprint_fail_ad','stats_posting_ai','stats_posting_ad','stats_posting_au')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 25) return error.InvalidBackupSchema;
    }
    if (version >= 13) {
        const semantic_queue = prepareOn(handle, "SELECT model_id,file_id,folder_id FROM pending_embeddings INDEXED BY idx_pending_embeddings_folder LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(semantic_queue);
        const acoustic_queue = prepareOn(handle, "SELECT algorithm_id,file_id,folder_id FROM pending_fingerprints INDEXED BY idx_pending_fingerprints_folder LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(acoustic_queue);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('pending_embeddings_owner_ai','pending_embeddings_file_ai','pending_embeddings_file_au','pending_embeddings_result_ai','pending_embeddings_result_au','pending_embeddings_result_ad','pending_embeddings_failure_ai','pending_embeddings_failure_au','pending_embeddings_failure_ad','pending_fingerprints_owner_ai','pending_fingerprints_file_ai','pending_fingerprints_file_au','pending_fingerprints_result_ai','pending_fingerprints_result_au','pending_fingerprints_result_ad','pending_fingerprints_failure_ai','pending_fingerprints_failure_au','pending_fingerprints_failure_ad')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 18) return error.InvalidBackupSchema;
    }
    if (version >= 19) {
        const blocks = prepareOn(handle, "SELECT b.model_id,b.block_no,b.ids,b.hashes,b.codes,d.model_id,d.block_no FROM semantic_sq8_blocks b,semantic_sq8_dirty d LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(blocks);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN (" ++ semantic_blocks.triggerNames ++ ")") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != semantic_blocks.triggerCount) return error.InvalidBackupSchema;
    }
    if (version >= 20) {
        // Exactly one detailed-waveform LRU index remains.
        const lru = prepareOn(handle, "SELECT (SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_waveform_tiers_detail_lru')=1 AND (SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_waveform_detailed_lru')=0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(lru);
        if (c.sqlite3_step(lru) != c.SQLITE_ROW or c.sqlite3_column_int(lru, 0) != 1) return error.InvalidBackupSchema;
    }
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

test "every migration step chain reproduces the schema of a new catalog" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/steps.sqlite", .{root}, 0);
    defer allocator.free(path);
    const Schema = struct {
        fn dump(a: std.mem.Allocator) ![]u8 {
            const stmt = try prepareLocked("SELECT type||'|'||name||'|'||coalesce(sql,'') FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name");
            defer _ = c.sqlite3_finalize(stmt);
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(a);
            while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                try text.appendSlice(a, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                try text.append(a, '\n');
            }
            return text.toOwnedSlice(a);
        }
    };
    try open(allocator, path);
    defer close();
    const fresh = try Schema.dump(allocator);
    defer allocator.free(fresh);
    // Removing what versions 11...20 added, cumulatively, yields each older
    // schema; reopening must step it back to the new-catalog schema.
    const removals = [_][:0]const u8{
        optimization_schema.duplicate_waveform_lru ++ "PRAGMA user_version=19;",
        semantic_blocks.dropForTests ++ "PRAGMA user_version=18;",
        selects.dropForTests ++ "PRAGMA user_version=17;",
        category_schema.dropForTests ++ "PRAGMA user_version=16;",
        metadata_schema.dropForTests ++ "PRAGMA user_version=15;",
        move_schema.dropForTests ++ "PRAGMA user_version=14;",
        storage_schema.dropForTests ++ "PRAGMA user_version=13;",
        refinement_schema.dropForTests ++ "PRAGMA user_version=12;",
        optimization_schema.dropForTests ++ "PRAGMA user_version=11;",
        DROP_QUANTIZED_INDEX_SQL ++ "PRAGMA user_version=10;",
    };
    for (removals, 0..) |_, depth| {
        for (removals[0 .. depth + 1]) |sql| try execLocked(sql);
        close();
        try open(allocator, path);
        try std.testing.expectEqual(SCHEMA_VERSION, try schemaVersion());
        const migrated = try Schema.dump(allocator);
        defer allocator.free(migrated);
        try std.testing.expectEqualStrings(fresh, migrated);
    }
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
