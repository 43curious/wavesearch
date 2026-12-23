//! Catalog backup: split from db.zig, sharing its connection, locks and helpers.
const std = @import("std");
const vector = @import("vector.zig");
const fingerprint = @import("fingerprint.zig");
const query_cancel = @import("query.zig");
const optimization_schema = @import("schema_optimizations.zig");
const refinement_schema = @import("refinement_schema.zig");
const semantic_blocks = @import("semantic_blocks.zig");
const c = @import("c");
const storage_schema = @import("storage_schema.zig");
const move_schema = @import("move_schema.zig");
const metadata_schema = @import("metadata_schema.zig");
const db = @import("db.zig");
const sync = @import("sync.zig");

pub const IntegrityReport = struct {
    checks_run: u32 = 0,
    errors_found: u32 = 0,
};

fn deletePath(path: []const u8) void {
    std.Io.Dir.cwd().deleteFile(sync.blockingIo(), path) catch {};
}

fn replacePath(source: []const u8, dest: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    try std.Io.Dir.rename(cwd, source, cwd, dest, sync.blockingIo());
}

fn scalarCheckLocked(sql: [*:0]const u8) !u32 {
    const stmt = try db.prepareLocked(sql);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.IntegrityCheckFailed;
    const raw = c.sqlite3_column_int64(stmt, 0);
    if (raw <= 0) return 0;
    return @intCast(@min(raw, std.math.maxInt(u32)));
}

fn runBackup(dst: *c.sqlite3, src: *c.sqlite3) !void {
    const backup = c.sqlite3_backup_init(dst, "main", src, "main") orelse return error.BackupInitFailed;
    const step = c.sqlite3_backup_step(backup, -1);
    const finish = c.sqlite3_backup_finish(backup);
    if (step != c.SQLITE_DONE or finish != c.SQLITE_OK) return error.BackupFailed;
}

fn checkPragmaOk(handle: *c.sqlite3, sql: [*:0]const u8) !bool {
    const stmt = try db.prepareOn(handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return false;
    return std.mem.eql(u8, db.columnSlice(stmt, 0), "ok") and c.sqlite3_step(stmt) == c.SQLITE_DONE;
}

pub fn integrityCheck(full: bool) !IntegrityReport {
    db.lock();
    defer db.mutex.unlock();
    var report = IntegrityReport{};
    const pragma: [*:0]const u8 = if (full) "PRAGMA integrity_check" else "PRAGMA quick_check";
    const stmt = try db.prepareLocked(pragma);
    defer _ = c.sqlite3_finalize(stmt);
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.IntegrityCheckFailed;
        report.checks_run += 1;
        if (!std.mem.eql(u8, db.columnSlice(stmt, 0), "ok")) report.errors_found += 1;
    }
    report.errors_found += try scalarCheckLocked(optimization_schema.check);
    report.checks_run += 1;
    const foreign_keys = try db.prepareLocked("PRAGMA foreign_key_check");
    defer _ = c.sqlite3_finalize(foreign_keys);
    while (true) {
        const rc = c.sqlite3_step(foreign_keys);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.IntegrityCheckFailed;
        report.checks_run += 1;
        report.errors_found += 1;
    }
    report.checks_run += 9;
    report.errors_found += try storedFingerprintErrorsOn(try db.handleLocked());
    for ([_][*:0]const u8{
        "SELECT COUNT(*) FROM file_embeddings e JOIN embedding_models m ON m.id=e.model_id WHERE length(e.vector)!=m.dimension*4",
        storage_schema.check,
        move_schema.check,
        metadata_schema.check,
        "SELECT (SELECT COUNT(*) FROM files)!=(SELECT COUNT(*) FROM files_fts)",
        "SELECT (SELECT COUNT(*) FROM files)!=(SELECT COUNT(*) FROM files_trigram)",
        "SELECT COUNT(*) FROM waveform_tiers w JOIN files f ON f.id=w.file_id WHERE w.source_content_hash!=f.content_hash OR w.source_file_size!=f.file_size OR w.source_mtime_ns!=f.mtime_ns OR w.universal_bytes!=length(w.universal_blob) OR (w.detailed_blob IS NULL)!=(w.detailed_bytes=0) OR (w.detailed_blob IS NOT NULL AND w.detailed_bytes!=length(w.detailed_blob))",
        "SELECT (SELECT COALESCE(SUM(detailed_bytes),0) FROM waveform_tiers)>detailed_budget_bytes FROM waveform_cache_state WHERE singleton=1",
        "SELECT NOT((waveform_claimed_file_id=0 AND waveform_claim_token=0 AND waveform_claim_until_ns=0) OR (waveform_claimed_file_id>0 AND waveform_claim_token!=0 AND waveform_claim_until_ns>0 AND EXISTS(SELECT 1 FROM files WHERE id=waveform_claimed_file_id) AND NOT EXISTS(SELECT 1 FROM waveform_tiers WHERE file_id=waveform_claimed_file_id))) FROM waveform_cache_state WHERE singleton=1",
    }) |sql| {
        report.errors_found += try scalarCheckLocked(sql);
    }
    if (full) {
        report.errors_found += try scalarCheckLocked(refinement_schema.check);
        report.checks_run += 3;
        db.execLocked("INSERT INTO files_fts(files_fts,rank) VALUES('integrity-check',1);") catch {
            report.errors_found += 1;
        };
        db.execLocked("INSERT INTO files_trigram(files_trigram,rank) VALUES('integrity-check',1);") catch {
            report.errors_found += 1;
        };

        const vectors = try db.prepareLocked("SELECT m.dimension,e.vector FROM file_embeddings e JOIN embedding_models m ON m.id=e.model_id");
        defer _ = c.sqlite3_finalize(vectors);
        while (true) {
            const rc = c.sqlite3_step(vectors);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.IntegrityCheckFailed;
            report.checks_run += 1;
            const dimension_raw = c.sqlite3_column_int64(vectors, 0);
            const blob = c.sqlite3_column_blob(vectors, 1);
            if (dimension_raw <= 0 or dimension_raw > vector.MAX_DIMENSION or blob == null) {
                report.errors_found += 1;
                continue;
            }
            const dimension: usize = @intCast(dimension_raw);
            const decoded = std.heap.c_allocator.alloc(f32, dimension) catch return error.OutOfMemory;
            defer std.heap.c_allocator.free(decoded);
            const byte_len: usize = @intCast(c.sqlite3_column_bytes(vectors, 1));
            vector.decodeNormalizedInto(@as([*]const u8, @ptrCast(blob.?))[0..byte_len], decoded) catch {
                report.errors_found += 1;
            };
        }

        const fingerprints = try db.prepareLocked("SELECT algorithm_id,file_id,landmarks FROM file_fingerprints");
        defer _ = c.sqlite3_finalize(fingerprints);
        const posting_rows = try db.prepareLocked("SELECT token_hash FROM fingerprint_postings WHERE algorithm_id=? AND file_id=? ORDER BY token_hash");
        defer _ = c.sqlite3_finalize(posting_rows);
        while (true) {
            const rc = c.sqlite3_step(fingerprints);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.IntegrityCheckFailed;
            report.checks_run += 1;
            const blob = c.sqlite3_column_blob(fingerprints, 2) orelse {
                report.errors_found += 1;
                continue;
            };
            const byte_len: usize = @intCast(c.sqlite3_column_bytes(fingerprints, 2));
            const landmarks = fingerprint.deserialize(std.heap.c_allocator, @as([*]const u8, @ptrCast(blob))[0..byte_len]) catch {
                report.errors_found += 1;
                continue;
            };
            defer std.heap.c_allocator.free(landmarks);
            const expected = fingerprint.selectors(std.heap.c_allocator, landmarks) catch return error.OutOfMemory;
            defer std.heap.c_allocator.free(expected);
            std.mem.sort(u32, expected, {}, std.sort.asc(u32));
            _ = c.sqlite3_reset(posting_rows);
            _ = c.sqlite3_clear_bindings(posting_rows);
            try db.bindInt64(posting_rows, 1, c.sqlite3_column_int64(fingerprints, 0));
            try db.bindInt(posting_rows, 2, c.sqlite3_column_int(fingerprints, 1));
            var posting_index: usize = 0;
            var posting_mismatch = false;
            while (true) {
                const posting_rc = c.sqlite3_step(posting_rows);
                if (posting_rc == c.SQLITE_DONE) break;
                if (posting_rc != c.SQLITE_ROW) return error.IntegrityCheckFailed;
                const stored_hash = c.sqlite3_column_int64(posting_rows, 0);
                if (posting_index >= expected.len or stored_hash != expected[posting_index]) posting_mismatch = true;
                posting_index += 1;
            }
            if (posting_mismatch or posting_index != expected.len) report.errors_found += 1;
        }
        report.checks_run += 4;
        for ([_][*:0]const u8{
            "SELECT COUNT(*) FROM file_fingerprints p LEFT JOIN acoustic_groups g ON g.algorithm_id=p.algorithm_id AND g.file_id=p.file_id WHERE g.file_id IS NULL",
            "SELECT COUNT(*) FROM acoustic_groups g WHERE g.group_id!=(SELECT MIN(x.file_id) FROM acoustic_groups x WHERE x.algorithm_id=g.algorithm_id AND x.group_id=g.group_id) OR g.member_count!=(SELECT COUNT(*) FROM acoustic_groups x WHERE x.algorithm_id=g.algorithm_id AND x.group_id=g.group_id)",
            "SELECT COUNT(*) FROM acoustic_edges e JOIN acoustic_groups a ON a.algorithm_id=e.algorithm_id AND a.file_id=e.file_id_a JOIN acoustic_groups b ON b.algorithm_id=e.algorithm_id AND b.file_id=e.file_id_b WHERE a.group_id!=b.group_id",
            "SELECT COUNT(*) FROM acoustic_group_state WHERE dirty!=0",
        }) |sql| {
            report.errors_found += try scalarCheckLocked(sql);
        }
    }
    return report;
}

fn pathEqualsBaseSuffix(path: []const u8, base: []const u8, suffix: []const u8) bool {
    return path.len == base.len + suffix.len and std.mem.eql(u8, path[0..base.len], base) and std.mem.eql(u8, path[base.len..], suffix);
}

pub fn backupTo(path: []const u8) !void {
    db.lock();
    defer db.mutex.unlock();
    const live = try db.handleLocked();
    const live_name_ptr = c.sqlite3_db_filename(live, "main") orelse return error.BackupPathUnavailable;
    const live_name = std.mem.span(live_name_ptr);
    const resolved_path = try std.fs.path.resolve(std.heap.c_allocator, &.{path});
    defer std.heap.c_allocator.free(resolved_path);
    const resolved_live = try std.fs.path.resolve(std.heap.c_allocator, &.{live_name});
    defer std.heap.c_allocator.free(resolved_live);
    if (std.mem.eql(u8, resolved_path, resolved_live) or pathEqualsBaseSuffix(resolved_path, resolved_live, "-wal") or pathEqualsBaseSuffix(resolved_path, resolved_live, "-shm") or pathEqualsBaseSuffix(resolved_path, resolved_live, ".tmp") or pathEqualsBaseSuffix(resolved_path, resolved_live, ".restore.tmp")) return error.UnsafeBackupDestination;
    const temporary = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}.tmp", .{path}, 0);
    defer std.heap.c_allocator.free(temporary);
    deletePath(temporary);
    var destination: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(temporary.ptr, &destination, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
        if (destination) |handle| _ = c.sqlite3_close_v2(handle);
        return error.BackupOpenFailed;
    }
    const backup_result = runBackup(destination.?, try db.handleLocked());
    const close_result = c.sqlite3_close_v2(destination);
    backup_result catch |err| {
        deletePath(temporary);
        return err;
    };
    if (close_result != c.SQLITE_OK) {
        deletePath(temporary);
        return error.BackupFailed;
    }
    replacePath(temporary, path) catch {
        deletePath(temporary);
        return error.BackupRenameFailed;
    };
}

fn validateIdentityRowsOn(handle: *c.sqlite3) !void {
    const stmt = try db.prepareOn(handle, storage_schema.check);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW or c.sqlite3_column_int64(stmt, 0) != 0) return error.InvalidBackupSchema;
}

fn validateStoredFingerprintsOn(handle: *c.sqlite3) !void {
    if (try storedFingerprintErrorsOn(handle) != 0) return error.InvalidFingerprintBlob;
}

fn storedFingerprintErrorsOn(handle: *c.sqlite3) !u32 {
    const stmt = try db.prepareOn(handle, "SELECT token_count,landmarks FROM file_fingerprints");
    defer _ = c.sqlite3_finalize(stmt);
    var errors: u32 = 0;
    while (true) {
        try query_cancel.check();
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const ptr = c.sqlite3_column_blob(stmt, 1) orelse {
            errors += 1;
            continue;
        };
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
        const decoded = fingerprint.deserialize(std.heap.c_allocator, @as([*]const u8, @ptrCast(ptr))[0..len]) catch |err| {
            if (err == error.OutOfMemory or err == error.Cancelled) return err;
            errors += 1;
            continue;
        };
        defer std.heap.c_allocator.free(decoded);
        if (decoded.len == 0 or decoded.len != c.sqlite3_column_int64(stmt, 0)) errors += 1;
    }
    return errors;
}

fn migrateRestoredLocked() !void {
    const version = try db.userVersionLocked();
    try db.migrateLocked();
    if (version >= 11) {
        // Codes are derived, not trusted backup input. Rebuild before publication.
        try db.execLocked("BEGIN IMMEDIATE;");
        errdefer db.execLocked("ROLLBACK;") catch {};
        try db.execLocked("DELETE FROM semantic_sq8;");
        try db.execLocked(db.QUANTIZED_BACKFILL_SQL);
        try db.execLocked("COMMIT;");
    }
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    try db.execLocked(optimization_schema.reconcile);
    try db.execLocked(semantic_blocks.rebuild);
    // Pending rows are derived from canonical sources/results/failures. Rebuild
    // backup input so a stale or missing work row cannot strand refinement.
    try db.execLocked(refinement_schema.rebuild);
    try db.execLocked("DELETE FROM file_search_keys; INSERT INTO file_search_keys SELECT id,ws_name_key(name),ws_stem_key(name) FROM files;");
    try db.execLocked("COMMIT;");
    // A claim belongs to the process working against the source database, not
    // to a restored copy. Never publish an ephemeral lease from a backup.
    try db.execLocked("UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1;");
}

// Explicit offline upgrade: preserve the live database and require a NEW path.
// The caller can retain its original/backup and restore this verified copy.
pub fn compactTo(path: []const u8) !void {
    const io = sync.blockingIo();
    const reserved = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    reserved.close(io);
    errdefer std.Io.Dir.cwd().deleteFile(io, path) catch {};
    try backupTo(path);
    const path_z = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.c_allocator.free(path_z);
    var copy: ?*c.sqlite3 = null;
    defer {
        if (copy) |handle| {
            _ = c.sqlite3_close_v2(handle);
        }
    }
    if (c.sqlite3_open_v2(path_z, &copy, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) return error.OpenFailed;
    const handle = copy.?;
    try db.registerVectorFunctions(handle);
    if (c.sqlite3_exec(handle, "PRAGMA journal_mode=DELETE; PRAGMA page_size=16384; PRAGMA cache_size=-16384; VACUUM; PRAGMA foreign_keys=ON; INSERT INTO files_fts(files_fts,rank) VALUES('integrity-check',1); INSERT INTO files_trigram(files_trigram,rank) VALUES('integrity-check',1);", null, null, null) != c.SQLITE_OK) return error.CompactFailed;
    if (!try checkPragmaOk(handle, "PRAGMA integrity_check")) return error.CompactFailed;
    const foreign_keys = try db.prepareOn(handle, "PRAGMA foreign_key_check");
    defer _ = c.sqlite3_finalize(foreign_keys);
    if (c.sqlite3_step(foreign_keys) != c.SQLITE_DONE) return error.CompactFailed;
    try db.validateRestoreSchema(handle, db.SCHEMA_VERSION, false);
    try validateStoredFingerprintsOn(handle);
    try validateIdentityRowsOn(handle);
    const stats = try db.prepareOn(handle, optimization_schema.check);
    defer _ = c.sqlite3_finalize(stats);
    if (c.sqlite3_step(stats) != c.SQLITE_ROW or c.sqlite3_column_int(stats, 0) != 0) return error.DerivedStatsMismatch;
    const queues = try db.prepareOn(handle, refinement_schema.check);
    defer _ = c.sqlite3_finalize(queues);
    if (c.sqlite3_step(queues) != c.SQLITE_ROW or c.sqlite3_column_int(queues, 0) != 0) return error.RefinementQueueMismatch;
}

pub fn restoreFrom(path: []const u8) !void {
    db.index_connection_mutex.lock();
    defer db.index_connection_mutex.unlock();
    db.lock();
    defer db.mutex.unlock();
    const path_z = try std.heap.c_allocator.dupeSentinel(u8, path, 0);
    defer std.heap.c_allocator.free(path_z);
    var source: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(path_z.ptr, &source, c.SQLITE_OPEN_READONLY | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
        if (source) |handle| _ = c.sqlite3_close_v2(handle);
        return error.BackupOpenFailed;
    }
    defer _ = c.sqlite3_close_v2(source);
    try db.registerVectorFunctions(source.?);
    if (!(checkPragmaOk(source.?, "PRAGMA quick_check") catch return error.InvalidBackup)) return error.InvalidBackup;
    const version_stmt = db.prepareOn(source.?, "PRAGMA user_version") catch return error.InvalidBackup;
    defer _ = c.sqlite3_finalize(version_stmt);
    if (c.sqlite3_step(version_stmt) != c.SQLITE_ROW) return error.InvalidBackup;
    const source_version = c.sqlite3_column_int(version_stmt, 0);
    if (source_version > db.SCHEMA_VERSION) return error.FutureSchemaVersion;
    if (source_version < 3) return error.UnsupportedSchemaVersion;
    try db.validateRestoreSchema(source.?, source_version, false);
    // Stage and migrate the backup before touching the live connection. This
    // prevents a valid-SQLite but malformed legacy schema from destroying a
    // healthy live index when migration subsequently fails.
    const live = try db.handleLocked();
    const live_name_ptr = c.sqlite3_db_filename(live, "main") orelse return error.RestoreStagingFailed;
    const live_name = std.mem.span(live_name_ptr);
    const staged_path = try std.fmt.allocPrintSentinel(std.heap.c_allocator, "{s}.restore.tmp", .{live_name}, 0);
    defer std.heap.c_allocator.free(staged_path);
    deletePath(staged_path);
    var staged: ?*c.sqlite3 = null;
    if (c.sqlite3_open_v2(staged_path.ptr, &staged, c.SQLITE_OPEN_READWRITE | c.SQLITE_OPEN_CREATE | c.SQLITE_OPEN_NOMUTEX, null) != c.SQLITE_OK) {
        if (staged) |handle| _ = c.sqlite3_close_v2(handle);
        return error.RestoreStagingFailed;
    }
    errdefer {
        if (staged) |handle| _ = c.sqlite3_close_v2(handle);
        deletePath(staged_path);
    }
    try db.registerVectorFunctions(staged.?);
    try runBackup(staged.?, source.?);

    if (c.sqlite3_exec(staged, "PRAGMA foreign_keys=ON;", null, null, null) != c.SQLITE_OK) return error.PragmaFailed;
    db.db_handle = staged;
    const migration_result = migrateRestoredLocked();
    db.db_handle = live;
    migration_result catch |err| return err;

    if (!(checkPragmaOk(staged.?, "PRAGMA quick_check") catch return error.InvalidBackup)) return error.InvalidBackup;
    try db.validateRestoreSchema(staged.?, db.SCHEMA_VERSION, true);
    try validateStoredFingerprintsOn(staged.?);
    try validateIdentityRowsOn(staged.?);
    const foreign_key_stmt = db.prepareOn(staged.?, "PRAGMA foreign_key_check") catch return error.InvalidBackupSchema;
    defer _ = c.sqlite3_finalize(foreign_key_stmt);
    if (c.sqlite3_step(foreign_key_stmt) != c.SQLITE_DONE) return error.InvalidBackupSchema;

    const different_pages = blk: {
        const live_pages = try db.prepareOn(live, "PRAGMA page_size");
        defer _ = c.sqlite3_finalize(live_pages);
        const staged_pages = try db.prepareOn(staged.?, "PRAGMA page_size");
        defer _ = c.sqlite3_finalize(staged_pages);
        if (c.sqlite3_step(live_pages) != c.SQLITE_ROW or c.sqlite3_step(staged_pages) != c.SQLITE_ROW) return error.PragmaFailed;
        break :blk c.sqlite3_column_int(live_pages, 0) != c.sqlite3_column_int(staged_pages, 0);
    };
    db.embeddings.closeSemanticReader();
    db.closeLexicalReader();
    db.clearMainStmtCacheLocked();
    // SQLite cannot restore a different page size into a WAL destination.
    if (different_pages) try db.execLocked("PRAGMA journal_mode=DELETE;");
    errdefer if (different_pages) db.applyPragmasLocked() catch {};
    try runBackup(live, staged.?);
    if (c.sqlite3_close_v2(staged) != c.SQLITE_OK) return error.BackupFailed;
    staged = null;
    deletePath(staged_path);
    try db.applyPragmasLocked();
    db.bumpConnectionSerialLocked();
}
