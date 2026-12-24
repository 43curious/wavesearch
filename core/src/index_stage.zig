//! Folder scan staging: discardable manifests of a scan in progress, and the
//! atomic publication of a finished scan into the live catalog.
const std = @import("std");
const db = @import("db.zig");
const c = db.c;
const Technical = @import("wav_metadata.zig").Technical;
const ScannedFile = db.ScannedFile;
const bindInt = db.bindInt;
const bindInt64 = db.bindInt64;
const bindOptionalDigest = db.bindOptionalDigest;
const bindText = db.bindText;
const catalogRevisionOn = db.catalogRevisionOn;
const columnDigest = db.columnDigest;
const columnSlice = db.columnSlice;
const columnTechnical = db.columnTechnical;
const execOn = db.execOn;
const file_identity = @import("file_identity.zig");
const handleLocked = db.handleLocked;
const lock = db.lock;
const prepareOn = db.prepareOn;
const registerVectorFunctions = db.registerVectorFunctions;
const ucs = @import("ucs.zig");
const ws_sqlite_transient = db.ws_sqlite_transient;

/// Rows extracted by an older reader are re-read on the next scan even when
/// the source is unchanged. Version 8 adds compressed durations and drops
/// machine values from XML search text.
const METADATA_EXTRACTION_VERSION = "11";
const SAVE_METADATA = "INSERT INTO file_audio_metadata(file_id,channels,sample_rate,bit_depth,encoding,limited,extraction_version) VALUES(?,?,?,?,?,?," ++ METADATA_EXTRACTION_VERSION ++ ") ON CONFLICT(file_id) DO UPDATE SET channels=excluded.channels,sample_rate=excluded.sample_rate,bit_depth=excluded.bit_depth,encoding=excluded.encoding,limited=excluded.limited,extraction_version=" ++ METADATA_EXTRACTION_VERSION;

// Caller holds db.index_connection_mutex, so the captured catalog cannot be closed
// or replaced until this short-lived connection has finalized its statements.
const IndexConnection = struct {
    handle: *c.sqlite3,
    serial: u64,

    fn init() !IndexConnection {
        const identity = blk: {
            lock();
            defer db.mutex.unlock();
            _ = try handleLocked();
            break :blk .{ .path = try std.heap.c_allocator.dupeSentinel(u8, db.db_path_owned.?, 0), .serial = db.connection_serial };
        };
        defer std.heap.c_allocator.free(identity.path);
        const h = try db.openSecondaryConnection(
            identity.path,
            c.SQLITE_OPEN_READWRITE,
            "PRAGMA synchronous=NORMAL; PRAGMA foreign_keys=ON; PRAGMA cache_size=-8192; PRAGMA temp_store=FILE; PRAGMA temp.cache_size=-2048;",
            false,
        );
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
        db.index_connection_mutex.lock();
        defer db.index_connection_mutex.unlock();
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
                if (endsWithRelative(full_path, rel)) {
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

    /// Keeps the indexed row of a file the scan could not read, if any.
    pub fn retainUnreadableFile(self: *IndexStage, relative_path: []const u8) !void {
        try self.retainUnseen("UPDATE old_files SET seen=1 WHERE seen=0 AND relative_path=?1", relative_path);
    }

    /// Keeps every indexed row below a directory the scan could not list, except
    /// files it did observe there before the listing failed.
    pub fn retainUnreadableDirectory(self: *IndexStage, relative_path: []const u8) !void {
        // "dir/" through "dir0" ('/' + 1) bounds exactly the paths below dir.
        try self.retainUnseen("UPDATE old_files SET seen=1 WHERE seen=0 AND relative_path>=?1||'/' AND relative_path<?1||'0'", relative_path);
    }

    fn retainUnseen(self: *IndexStage, sql: [*:0]const u8, relative_path: []const u8) !void {
        if (self.old_count == 0) return;
        const stmt = try prepareOn(self.handle, sql);
        defer _ = c.sqlite3_finalize(stmt);
        try bindText(stmt, 1, relative_path);
        if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.StageWriteFailed;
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
        const moves = try prepareOn(self.handle, "SELECT o.file_id,s.relative_path,s.path,s.name,s.search_text,s.duration_ms,s.mtime_ns,s.content_hash,o.content_hash,o.sha256,s.file_size FROM old_files o JOIN scanned s ON s.sha256=o.sha256 AND s.file_size=o.file_size WHERE o.seen=0 AND o.sha256 IS NOT NULL AND NOT EXISTS(SELECT 1 FROM old_files p WHERE p.relative_path=s.relative_path) AND (SELECT COUNT(*) FROM old_files d WHERE d.sha256=o.sha256)=1 AND (SELECT COUNT(*) FROM scanned d WHERE d.sha256=s.sha256)=1 ORDER BY o.relative_path");
        defer _ = c.sqlite3_finalize(moves);
        // Subtree scans stage only changed directories into `old_files`, so
        // check uniqueness against the whole library's committed proofs via
        // `idx_selects_sha` before transferring any ID.
        const library_matches = try prepareOn(live, "SELECT COUNT(*) FROM file_move_identities m JOIN files f ON f.id=m.file_id WHERE m.sha256=?1 AND f.folder_id=?2");
        defer _ = c.sqlite3_finalize(library_matches);
        const move = try prepareOn(live, "UPDATE files SET relative_path=?,path=?,name=?,search_text=?,duration_ms=?,mtime_ns=?,content_hash=? WHERE id=?");
        defer _ = c.sqlite3_finalize(move);
        const observed = try prepareOn(self.handle, "UPDATE old_files SET seen=4 WHERE file_id=?");
        defer _ = c.sqlite3_finalize(observed);
        while (true) {
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
            const rc = c.sqlite3_step(moves);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StageReadFailed;
            const digest = db.columnDigest(moves, 9) orelse continue;
            _ = c.sqlite3_reset(library_matches);
            try bindOptionalDigest(library_matches, 1, digest);
            try bindInt(library_matches, 2, self.folder_id);
            if (c.sqlite3_step(library_matches) != c.SQLITE_ROW) return error.StepFailed;
            if (c.sqlite3_column_int64(library_matches, 0) != 1) continue;
            const id = c.sqlite3_column_int64(moves, 0);
            const mtime = c.sqlite3_column_int64(moves, 6);
            const hash = c.sqlite3_column_int64(moves, 7);
            const old_hash = c.sqlite3_column_int64(moves, 8);
            const tiers = try RetimedWaveforms.load(live, id, c.sqlite3_column_int64(moves, 10), mtime, hash);
            defer if (tiers) |value| value.deinit();
            _ = c.sqlite3_reset(move);
            for (1..5) |i| try bindText(move, @intCast(i), columnSlice(moves, @intCast(i)));
            try bindInt(move, 5, c.sqlite3_column_int(moves, 5));
            try bindInt64(move, 6, mtime);
            try bindInt64(move, 7, hash);
            try bindInt64(move, 8, id);
            const moved = blk: {
                db.verified_move_id = id;
                defer db.verified_move_id = 0;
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
        const update = try prepareOn(live, "UPDATE files SET path=?1||" ++ native_relative ++ " WHERE id=?3 AND path!=?1||" ++ native_relative);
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

/// Catalog relative paths always use '/', while full paths are native.
const native_relative = if (std.fs.path.sep == '\\') "replace(?2,'/','\\')" else "?2";

fn endsWithRelative(full_path: []const u8, relative: []const u8) bool {
    if (full_path.len < relative.len) return false;
    for (full_path[full_path.len - relative.len ..], relative) |actual, expected| {
        if (actual != if (expected == '/') std.fs.path.sep else expected) return false;
    }
    return true;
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

    fn load(handle: *c.sqlite3, id: i64, size: i64, mtime: i64, hash: i64) !?RetimedWaveforms {
        const stmt = try prepareOn(handle, "SELECT universal_blob,detailed_blob,codec_version,detailed_access_ns FROM waveform_tiers WHERE file_id=? AND (source_mtime_ns!=? OR source_content_hash!=? OR source_file_size!=?)");
        defer _ = c.sqlite3_finalize(stmt);
        try bindInt64(stmt, 1, id);
        try bindInt64(stmt, 2, mtime);
        try bindInt64(stmt, 3, hash);
        try bindInt64(stmt, 4, size);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) return null;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const universal = (try retime(stmt, 0, size, mtime, hash)) orelse return null;
        errdefer std.heap.c_allocator.free(universal);
        return .{ .universal = universal, .detailed = try retime(stmt, 1, size, mtime, hash), .hash = hash, .size = size, .codec = c.sqlite3_column_int(stmt, 2), .access = c.sqlite3_column_int64(stmt, 3) };
    }

    fn retime(stmt: *c.sqlite3_stmt, column: c_int, size: i64, mtime: i64, hash: i64) !?[]u8 {
        const waveform = @import("waveform.zig");
        const len = c.sqlite3_column_bytes(stmt, column);
        if (len <= 0 or len > 4 * 1024 * 1024) return null;
        const ptr = c.sqlite3_column_blob(stmt, column) orelse return null;
        const bytes = @as([*]const u8, @ptrCast(ptr))[0..@intCast(len)];
        const result = waveform.deserialize(std.heap.c_allocator, bytes) catch return null;
        defer result.deinit();
        result.source_file_size = size;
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

/// Republishes one file whose descriptive metadata or name WaveSearch changed.
/// Its audio is the same, so analysis is rebound as for a verified move.
pub fn publishEdit(file_id: i32, old_hash: i64, file: ScannedFile) !void {
    db.index_connection_mutex.lock();
    defer db.index_connection_mutex.unlock();
    const live = try IndexConnection.init();
    defer live.deinit();
    const h = live.handle;
    try execOn(h, "BEGIN IMMEDIATE;");
    errdefer execOn(h, "ROLLBACK;") catch {};
    const tiers = try RetimedWaveforms.load(h, file_id, file.file_size, file.mtime_ns, file.content_hash);
    defer if (tiers) |value| value.deinit();
    {
        const update = try prepareOn(h, "UPDATE files SET relative_path=?,path=?,name=?,search_text=?,duration_ms=?,file_size=?,mtime_ns=?,content_hash=? WHERE id=? AND content_hash=?");
        defer _ = c.sqlite3_finalize(update);
        for ([_][]const u8{ file.relative_path, file.path, file.name, file.search_text }, 1..) |value, i| try bindText(update, @intCast(i), value);
        try bindInt(update, 5, file.duration_ms);
        for ([_]i64{ file.file_size, file.mtime_ns, file.content_hash, file_id, old_hash }, 6..) |value, i| try bindInt64(update, @intCast(i), value);
        db.verified_move_id = file_id;
        defer db.verified_move_id = 0;
        if (c.sqlite3_step(update) != c.SQLITE_DONE) return error.UpdateFailed;
        if (c.sqlite3_changes(h) == 0) return error.StaleContentIdentity;
    }
    if (tiers) |value| try value.restore(h, file_id, file.mtime_ns);
    try rebindAnalysisOn(h, file_id, old_hash, file.content_hash);
    {
        // The update's triggers cleared what described the previous bytes.
        const details = try prepareOn(h, "UPDATE files SET description=?,ucs_id=?,identity_kind=?,hash_algorithm=? WHERE id=?");
        defer _ = c.sqlite3_finalize(details);
        try bindText(details, 1, file.description);
        if (file.ucs_id) |id| try bindInt64(details, 2, id);
        try bindInt64(details, 3, @backingInt(file.identity_kind));
        try bindInt64(details, 4, @backingInt(file.hash_algorithm));
        try bindInt(details, 5, file_id);
        if (c.sqlite3_step(details) != c.SQLITE_DONE) return error.UpdateFailed;
    }
    if (file.metadata != null) {
        const metadata = try prepareOn(h, SAVE_METADATA);
        defer _ = c.sqlite3_finalize(metadata);
        try bindInt64(metadata, 1, file_id);
        try bindTechnical(metadata, 2, file.metadata);
        if (c.sqlite3_step(metadata) != c.SQLITE_DONE) return error.UpdateFailed;
    }
    if (file.sha256) |digest| try db.saveMoveDigestOn(h, file_id, digest);
    try execOn(h, "COMMIT;");
}

pub fn applyFolderIndex(folder_id: i32, files: []const ScannedFile) !void {
    return applyFolderIndexCancellable(folder_id, files, null);
}

pub fn applyFolderIndexCancellable(folder_id: i32, files: []const ScannedFile, cancel: ?*const std.atomic.Value(bool)) !void {
    return applyFolderIndexRows(folder_id, files, null, cancel);
}

fn applyFolderIndexRows(folder_id: i32, files: []const ScannedFile, stage: ?*IndexStage, cancel: ?*const std.atomic.Value(bool)) !void {
    db.index_connection_mutex.lock();
    defer db.index_connection_mutex.unlock();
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
    const update_metadata_fields = try prepareOn(h, "UPDATE files SET search_text=?1,duration_ms=?2 WHERE id=?3 AND (search_text!=?1 OR duration_ms!=?2)");
    defer _ = c.sqlite3_finalize(update_metadata_fields);
    const update_metadata = try prepareOn(h, SAVE_METADATA);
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
            _ = c.sqlite3_reset(update_metadata_fields);
            try bindText(update_metadata_fields, 1, file.search_text);
            try bindInt(update_metadata_fields, 2, file.duration_ms);
            try bindInt64(update_metadata_fields, 3, published_id);
            if (c.sqlite3_step(update_metadata_fields) != c.SQLITE_DONE) return error.UpdateFailed;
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

fn bindTechnical(stmt: *c.sqlite3_stmt, first: c_int, metadata: ?Technical) !void {
    const values = if (metadata) |m| [_]?u32{ m.channels, m.sample_rate, m.bit_depth, m.encoding, @intFromBool(m.limited) } else [_]?u32{ null, null, null, null, null };
    for (values, 0..) |value, i| {
        const index = first + @as(c_int, @intCast(i));
        if (value) |n| try bindInt64(stmt, index, n) else if (c.sqlite3_bind_null(stmt, index) != c.SQLITE_OK) return error.BindFailed;
    }
}
