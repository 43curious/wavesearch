//! Catalog fingerprints: split from db.zig, sharing its connection, locks and helpers.
const std = @import("std");
const audio_formats = @import("audio_formats.zig");
const builtin = @import("builtin");
const fingerprint = @import("fingerprint.zig");
const query_cancel = @import("query.zig");
const c = @import("c");
const Candidate = @import("types.zig").SearchCandidate;
const db = @import("db.zig");

var acoustic_group_rebuild_serial: u64 = 0;
pub const FingerprintBlob = struct {
    file_id: i32,
    source_content_hash: i64,
    landmarks: []u8,

    pub fn deinit(self: *FingerprintBlob, allocator: std.mem.Allocator) void {
        allocator.free(self.landmarks);
        self.* = undefined;
    }
};

pub const FingerprintStatus = struct {
    indexed: i64,
    pending: i64,
    failed: i64,
};

pub fn ensureFingerprintAlgorithm(algorithm_key: []const u8) !i64 {
    db.lock();
    defer db.mutex.unlock();
    return ensureFingerprintAlgorithmLocked(algorithm_key);
}

/// Caller holds `db.mutex`.
pub fn ensureFingerprintAlgorithmLocked(algorithm_key: []const u8) !i64 {
    if (algorithm_key.len == 0 or algorithm_key.len > 256) return error.InvalidAlgorithmKey;
    const insert = try db.prepareLocked("INSERT OR IGNORE INTO fingerprint_algorithms(algorithm_key) VALUES(?)");
    defer _ = c.sqlite3_finalize(insert);
    try db.bindText(insert, 1, algorithm_key);
    if (c.sqlite3_step(insert) != c.SQLITE_DONE) return error.InsertFailed;
    const lookup = try db.prepareLocked("SELECT id FROM fingerprint_algorithms WHERE algorithm_key=?");
    defer _ = c.sqlite3_finalize(lookup);
    try db.bindText(lookup, 1, algorithm_key);
    if (c.sqlite3_step(lookup) != c.SQLITE_ROW) return error.AlgorithmNotFound;
    return c.sqlite3_column_int64(lookup, 0);
}

pub fn pendingFingerprintFiles(allocator: std.mem.Allocator, algorithm_id: i64, folder_id: ?i32, limit: usize) ![]db.embeddings.PendingSemanticFile {
    return pendingFingerprintFilesAfter(allocator, algorithm_id, folder_id, limit, 0, .all);
}

pub fn pendingFingerprintFilesAfter(allocator: std.mem.Allocator, algorithm_id: i64, folder_id: ?i32, limit: usize, after_id: i32, formats: db.embeddings.PendingFormats) ![]db.embeddings.PendingSemanticFile {
    db.lock();
    defer db.mutex.unlock();
    if (limit == 0) return allocator.alloc(db.embeddings.PendingSemanticFile, 0);
    const stmt = try db.embeddings.preparePendingLocked("pending_fingerprints", "algorithm_id", folder_id != null, formats);
    defer _ = c.sqlite3_finalize(stmt);
    defer if (builtin.is_test) {
        db.pending_query_steps[1] += @intCast(c.sqlite3_stmt_status(stmt, c.SQLITE_STMTSTATUS_VM_STEP, 0));
    };
    var index: c_int = 1;
    try db.bindInt64(stmt, index, algorithm_id);
    index += 1;
    if (folder_id) |folder| {
        try db.bindInt(stmt, index, folder);
        index += 1;
    }
    try db.bindInt(stmt, index, after_id);
    index += 1;
    try db.bindInt(stmt, index, @intCast(@min(limit, @as(usize, std.math.maxInt(i32)))));
    var files: std.ArrayList(db.embeddings.PendingSemanticFile) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    while (true) {
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const path = c.sqlite3_column_text(stmt, 1) orelse return error.InvalidStoredPath;
        const path_len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
        try files.append(allocator, .{
            .id = c.sqlite3_column_int(stmt, 0),
            .path = try allocator.dupe(u8, path[0..path_len]),
            .source_content_hash = c.sqlite3_column_int64(stmt, 2),
        });
    }
    return files.toOwnedSlice(allocator);
}

pub fn upsertFingerprint(algorithm_id: i64, file_id: i32, source_content_hash: i64, blob: []const u8, selectors_list: []const u32) !void {
    return publishFingerprint(algorithm_id, file_id, source_content_hash, blob, selectors_list, null);
}

/// Refinement commits the fingerprint, postings and verified edges together.
/// A failed/cancelled caller before this commit leaves the file pending.
pub fn upsertFingerprintWithEdges(algorithm_id: i64, file_id: i32, source_content_hash: i64, blob: []const u8, selectors_list: []const u32, edges: []const AcousticEdge) !void {
    return publishFingerprint(algorithm_id, file_id, source_content_hash, blob, selectors_list, edges);
}

fn publishFingerprint(algorithm_id: i64, file_id: i32, source_content_hash: i64, blob: []const u8, selectors_list: []const u32, edges: ?[]const AcousticEdge) !void {
    if (blob.len == 0 or selectors_list.len > fingerprint.SELECTOR_COUNT) return error.InvalidFingerprint;
    const decoded = try fingerprint.deserialize(std.heap.c_allocator, blob);
    defer std.heap.c_allocator.free(decoded);
    if (decoded.len == 0) return error.InvalidFingerprint;
    try query_cancel.check();
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const file = try db.prepareLocked("SELECT content_hash FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(file);
    try db.bindInt(file, 1, file_id);
    if (c.sqlite3_step(file) != c.SQLITE_ROW) return error.FileNotFound;
    if (c.sqlite3_column_int64(file, 0) != source_content_hash) return error.StaleContentHash;
    if (edges == null) {
        const clear_edges = try db.prepareLocked("DELETE FROM acoustic_edges WHERE algorithm_id=? AND (file_id_a=? OR file_id_b=?)");
        defer _ = c.sqlite3_finalize(clear_edges);
        try db.bindInt64(clear_edges, 1, algorithm_id);
        try db.bindInt(clear_edges, 2, file_id);
        try db.bindInt(clear_edges, 3, file_id);
        if (c.sqlite3_step(clear_edges) != c.SQLITE_DONE) return error.DeleteFailed;
    }
    const clear_group = try db.prepareLocked("DELETE FROM acoustic_groups WHERE algorithm_id=? AND file_id=?");
    defer _ = c.sqlite3_finalize(clear_group);
    try db.bindInt64(clear_group, 1, algorithm_id);
    try db.bindInt(clear_group, 2, file_id);
    if (c.sqlite3_step(clear_group) != c.SQLITE_DONE) return error.DeleteFailed;
    const upsert = try db.prepareLocked("INSERT INTO file_fingerprints(algorithm_id,file_id,source_content_hash,token_count,landmarks,storage_version) VALUES(?,?,?,?,?,1) " ++
        "ON CONFLICT(algorithm_id,file_id) DO UPDATE SET source_content_hash=excluded.source_content_hash,token_count=excluded.token_count,landmarks=excluded.landmarks,storage_version=1");
    defer _ = c.sqlite3_finalize(upsert);
    try db.bindInt64(upsert, 1, algorithm_id);
    try db.bindInt(upsert, 2, file_id);
    try db.bindInt64(upsert, 3, source_content_hash);
    try db.bindInt(upsert, 4, @intCast(decoded.len));
    if (c.sqlite3_bind_blob(upsert, 5, blob.ptr, @intCast(blob.len), db.ws_sqlite_transient()) != c.SQLITE_OK) return error.BindFailed;
    if (c.sqlite3_step(upsert) != c.SQLITE_DONE) return error.InsertFailed;
    const dirty_group = try db.prepareLocked("INSERT INTO acoustic_group_state(algorithm_id,dirty) VALUES(?,1) ON CONFLICT(algorithm_id) DO UPDATE SET dirty=1");
    defer _ = c.sqlite3_finalize(dirty_group);
    try db.bindInt64(dirty_group, 1, algorithm_id);
    if (c.sqlite3_step(dirty_group) != c.SQLITE_DONE) return error.InsertFailed;
    const singleton_group = try db.prepareLocked("INSERT INTO acoustic_groups(algorithm_id,file_id,group_id,member_count,confidence_ppm) VALUES(?,?,?,1,0)");
    defer _ = c.sqlite3_finalize(singleton_group);
    try db.bindInt64(singleton_group, 1, algorithm_id);
    try db.bindInt(singleton_group, 2, file_id);
    try db.bindInt(singleton_group, 3, file_id);
    if (c.sqlite3_step(singleton_group) != c.SQLITE_DONE) return error.InsertFailed;
    const clear_postings = try db.prepareLocked("DELETE FROM fingerprint_postings WHERE algorithm_id=? AND file_id=?");
    defer _ = c.sqlite3_finalize(clear_postings);
    try db.bindInt64(clear_postings, 1, algorithm_id);
    try db.bindInt(clear_postings, 2, file_id);
    if (c.sqlite3_step(clear_postings) != c.SQLITE_DONE) return error.DeleteFailed;
    const posting = try db.prepareLocked("INSERT INTO fingerprint_postings(algorithm_id,token_hash,file_id) VALUES(?,?,?)");
    defer _ = c.sqlite3_finalize(posting);
    for (selectors_list) |token_hash| {
        _ = c.sqlite3_reset(posting);
        _ = c.sqlite3_clear_bindings(posting);
        try db.bindInt64(posting, 1, algorithm_id);
        try db.bindInt64(posting, 2, token_hash);
        try db.bindInt(posting, 3, file_id);
        if (c.sqlite3_step(posting) != c.SQLITE_DONE) return error.InsertFailed;
    }
    const clear_failure = try db.prepareLocked("DELETE FROM fingerprint_failures WHERE algorithm_id=? AND file_id=?");
    defer _ = c.sqlite3_finalize(clear_failure);
    try db.bindInt64(clear_failure, 1, algorithm_id);
    try db.bindInt(clear_failure, 2, file_id);
    if (c.sqlite3_step(clear_failure) != c.SQLITE_DONE) return error.DeleteFailed;
    if (edges) |verified| try replaceAcousticEdgesLocked(algorithm_id, file_id, verified);
    try db.execLocked("COMMIT;");
}

/// Clears failures that core refinement recorded for formats it cannot
/// decode, so host decoding retries them. Host failures use another code.
pub fn clearCoreCompressedFailures() !void {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("DELETE FROM embedding_failures WHERE error_code='unsupported' AND file_id IN (SELECT f.id FROM files f WHERE NOT " ++ audio_formats.core_decoded_path_sql ++ ");" ++
        "DELETE FROM fingerprint_failures WHERE error_code='decode' AND file_id IN (SELECT f.id FROM files f WHERE NOT " ++ audio_formats.core_decoded_path_sql ++ ");");
}

pub fn recordFingerprintFailure(algorithm_id: i64, file_id: i32, source_content_hash: i64, code: []const u8, detail: []const u8) !void {
    if (code.len == 0 or code.len > 128 or detail.len > 4096) return error.InvalidFailureDetail;
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("INSERT INTO fingerprint_failures(algorithm_id,file_id,source_content_hash,error_code,detail) SELECT ?1,?2,?3,?4,?5 WHERE EXISTS(SELECT 1 FROM files WHERE id=?2 AND content_hash=?3) AND NOT EXISTS(SELECT 1 FROM file_fingerprints WHERE algorithm_id=?1 AND file_id=?2 AND source_content_hash=?3) " ++
        "ON CONFLICT(algorithm_id,file_id) DO UPDATE SET source_content_hash=excluded.source_content_hash,error_code=excluded.error_code,detail=excluded.detail");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, algorithm_id);
    try db.bindInt(stmt, 2, file_id);
    try db.bindInt64(stmt, 3, source_content_hash);
    try db.bindText(stmt, 4, code);
    try db.bindText(stmt, 5, detail);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.InsertFailed;
}

pub fn loadFingerprint(allocator: std.mem.Allocator, algorithm_id: i64, file_id: i32) !?FingerprintBlob {
    const rows = try loadFingerprintBatch(allocator, algorithm_id, &.{file_id});
    defer allocator.free(rows);
    return if (rows.len == 0) null else rows[0];
}

// At most eight validated blobs (<6.4 MB), one prepared statement/lock per batch.
pub fn loadFingerprintBatch(allocator: std.mem.Allocator, algorithm_id: i64, ids: []const i32) ![]FingerprintBlob {
    if (ids.len > 8) return error.FingerprintBatchTooLarge;
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT p.source_content_hash,p.landmarks FROM file_fingerprints p JOIN files f ON f.id=p.file_id AND f.content_hash=p.source_content_hash WHERE p.algorithm_id=? AND p.file_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt64(stmt, 1, algorithm_id);
    var rows: std.ArrayList(FingerprintBlob) = .empty;
    errdefer {
        for (rows.items) |*row| row.deinit(allocator);
        rows.deinit(allocator);
    }
    for (ids) |id| {
        try query_cancel.check();
        _ = c.sqlite3_reset(stmt);
        try db.bindInt(stmt, 2, id);
        const rc = c.sqlite3_step(stmt);
        if (rc == c.SQLITE_DONE) continue;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const raw = c.sqlite3_column_blob(stmt, 1) orelse return error.InvalidFingerprintBlob;
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, 1));
        if (len == 0 or len > fingerprint.MAX_LANDMARKS * 11 + 32) return error.InvalidFingerprintBlob;
        const blob = try allocator.dupe(u8, @as([*]const u8, @ptrCast(raw))[0..len]);
        errdefer allocator.free(blob);
        try rows.append(allocator, .{ .file_id = id, .source_content_hash = c.sqlite3_column_int64(stmt, 0), .landmarks = blob });
    }
    return rows.toOwnedSlice(allocator);
}

const FINGERPRINT_NEIGHBOR_SLOTS: usize = 27;
const FINGERPRINT_NEIGHBOR_PLACEHOLDERS = "?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?";

fn bindFingerprintNeighborhood(stmt: *c.sqlite3_stmt, algorithm_id: i64, neighborhood: []const u32) !c_int {
    if (neighborhood.len > FINGERPRINT_NEIGHBOR_SLOTS) return error.InvalidFingerprintNeighborhood;
    try db.bindInt64(stmt, 1, algorithm_id);
    for (0..FINGERPRINT_NEIGHBOR_SLOTS) |index| {
        const parameter: c_int = @intCast(index + 2);
        if (index < neighborhood.len) {
            try db.bindInt64(stmt, parameter, neighborhood[index]);
        } else if (c.sqlite3_bind_null(stmt, parameter) != c.SQLITE_OK) return error.BindFailed;
    }
    return @intCast(FINGERPRINT_NEIGHBOR_SLOTS + 2);
}

pub const FINGERPRINT_POSTING_BUDGET: usize = 32768;
pub const FINGERPRINT_CANDIDATE_BUDGET: usize = 8192;
pub const FingerprintCandidateStats = struct { postings_read: usize = 0, peak_candidates: usize = 0, capped: bool = false };

pub fn fingerprintCandidateIds(allocator: std.mem.Allocator, algorithm_id: i64, selector_list: []const u32, folder_id: ?i32, limit: usize) ![]i32 {
    var stats = FingerprintCandidateStats{};
    return fingerprintCandidateIdsWithStats(allocator, algorithm_id, selector_list, folder_id, limit, &stats);
}

pub fn fingerprintCandidateIdsWithStats(allocator: std.mem.Allocator, algorithm_id: i64, selector_list: []const u32, folder_id: ?i32, limit: usize, stats: *FingerprintCandidateStats) ![]i32 {
    stats.* = .{};
    if (selector_list.len > fingerprint.SELECTOR_COUNT) return error.InvalidFingerprint;
    if (limit == 0 or selector_list.len == 0) return allocator.alloc(i32, 0);
    db.lock();
    defer db.mutex.unlock();
    const handle = try db.handleLocked();
    const serial = db.connection_serial;
    const Probe = struct { hash: u32, df: u64 };
    const Selector = struct { hash: u32, df: u64 = 0, max_df: u64 = 0, probes: [27]Probe = undefined, count: usize = 0 };
    var selectors: [fingerprint.SELECTOR_COUNT]Selector = undefined;
    var selector_count: usize = 0;
    const frequencies = try db.prepareLocked("SELECT token_hash,document_count FROM fingerprint_df WHERE algorithm_id=? AND token_hash IN (" ++ FINGERPRINT_NEIGHBOR_PLACEHOLDERS ++ ")");
    defer _ = c.sqlite3_finalize(frequencies);
    for (selector_list) |hash| {
        try query_cancel.check();
        var duplicate = false;
        for (selectors[0..selector_count]) |s| if (s.hash == hash) {
            duplicate = true;
            break;
        };
        if (duplicate) continue;
        var selector = Selector{ .hash = hash };
        var neighbors: [27]u32 = undefined;
        _ = c.sqlite3_reset(frequencies);
        _ = try bindFingerprintNeighborhood(frequencies, algorithm_id, fingerprint.neighborHashes(hash, &neighbors));
        while (true) {
            const rc = c.sqlite3_step(frequencies);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const df: u64 = @intCast(@max(0, c.sqlite3_column_int64(frequencies, 1)));
            selector.probes[selector.count] = .{ .hash = @intCast(c.sqlite3_column_int64(frequencies, 0)), .df = df };
            selector.count += 1;
            selector.df +|= df;
            selector.max_df = @max(selector.max_df, df);
        }
        if (selector.count == 0) continue;
        std.mem.sort(Probe, selector.probes[0..selector.count], {}, struct {
            fn less(_: void, a: Probe, b: Probe) bool {
                return if (a.df == b.df) a.hash < b.hash else a.df < b.df;
            }
        }.less);
        selectors[selector_count] = selector;
        selector_count += 1;
    }
    // Each selector carries 27 probes. Block sort's 512-record scratch cache
    // can exhaust a small host stack once Linux pthread TLS is accounted for.
    std.sort.heap(Selector, selectors[0..selector_count], {}, struct {
        fn less(_: void, a: Selector, b: Selector) bool {
            return if (a.df == b.df) a.hash < b.hash else a.df < b.df;
        }
    }.less);
    const total = try db.prepareLocked("SELECT document_count FROM fingerprint_algorithms WHERE id=?");
    defer _ = c.sqlite3_finalize(total);
    try db.bindInt64(total, 1, algorithm_id);
    if (c.sqlite3_step(total) != c.SQLITE_ROW) return error.StepFailed;
    const documents: u64 = @intCast(@max(0, c.sqlite3_column_int64(total, 0)));
    const max_df = @max(@as(u64, 32), documents / 20);
    const postings = try db.prepareLocked(if (folder_id != null)
        "SELECT p.file_id FROM fingerprint_postings p CROSS JOIN files f ON f.id=p.file_id WHERE p.algorithm_id=? AND p.token_hash=? AND f.folder_id=? ORDER BY p.file_id LIMIT ?"
    else
        "SELECT p.file_id FROM fingerprint_postings p WHERE p.algorithm_id=? AND p.token_hash=? ORDER BY p.file_id LIMIT ?");
    defer _ = c.sqlite3_finalize(postings);
    var scores = std.AutoHashMap(i32, u64).init(allocator);
    defer scores.deinit();
    var visited = std.AutoHashMap(i32, void).init(allocator);
    defer visited.deinit();
    // ponytail: rare-first approximate candidates, hard 32K posting / 8K ID
    // ceilings. Increase only with measured acoustic recall; verification stays exact.
    // `ORDER BY file_id` favours older files only within the single probe that
    // reaches either ceiling; later probes are skipped (postings) or add no new
    // IDs (candidates) whatever their file IDs, so selector rarity decides the rest.
    for (0..2) |pass| {
        if (pass == 1 and scores.count() > 0) break;
        for (selectors[0..selector_count], 0..) |selector, index| {
            if (stats.postings_read == FINGERPRINT_POSTING_BUDGET) {
                stats.capped = true;
                break;
            }
            if (pass == 0 and documents >= 640 and selector.max_df > max_df) continue;
            if (pass == 1 and index >= 8) break;
            visited.clearRetainingCapacity();
            const weight = if (pass == 1) 1 else @as(u64, 1000000) / @max(@as(u64, 1), selector.df);
            for (selector.probes[0..selector.count]) |probe| {
                const remaining = FINGERPRINT_POSTING_BUDGET - stats.postings_read;
                if (remaining == 0) break;
                _ = c.sqlite3_reset(postings);
                try db.bindInt64(postings, 1, algorithm_id);
                try db.bindInt64(postings, 2, probe.hash);
                if (folder_id) |folder| {
                    try db.bindInt(postings, 3, folder);
                    try db.bindInt64(postings, 4, @intCast(remaining));
                } else {
                    try db.bindInt64(postings, 3, @intCast(remaining));
                }
                while (true) {
                    try query_cancel.check();
                    const rc = c.sqlite3_step(postings);
                    if (rc == c.SQLITE_DONE) break;
                    if (rc != c.SQLITE_ROW) return error.StepFailed;
                    stats.postings_read += 1;
                    const id = c.sqlite3_column_int(postings, 0);
                    const visit = try visited.getOrPut(id);
                    if (visit.found_existing) continue;
                    if (scores.count() == FINGERPRINT_CANDIDATE_BUDGET and !scores.contains(id)) {
                        stats.capped = true;
                        continue;
                    }
                    const score = try scores.getOrPut(id);
                    if (!score.found_existing) score.value_ptr.* = 0;
                    score.value_ptr.* +|= weight;
                }
            }
            // Hold the main connection for one selector's 27 probes at most,
            // so background writes and UI reads interleave. Candidates are
            // approximate; verification rereads fingerprints exactly.
            db.mutex.unlock();
            std.Thread.yield() catch {};
            db.lock();
            // A close/reopen in the gap leaves these statements on a zombie connection.
            const current = db.handleLocked() catch return error.ConcurrentCatalogChange;
            if (current != handle or db.connection_serial != serial) return error.ConcurrentCatalogChange;
        }
    }
    stats.capped = stats.capped or stats.postings_read == FINGERPRINT_POSTING_BUDGET;
    stats.peak_candidates = scores.count();
    const Ranked = struct {
        id: i32,
        score: u64,
        fn order(_: void, a: @This(), b: @This()) std.math.Order {
            return if (a.score == b.score) std.math.order(b.id, a.id) else std.math.order(a.score, b.score);
        }
    };
    var heap = std.PriorityQueue(Ranked, void, Ranked.order).initContext({});
    defer heap.deinit(allocator);
    var iterator = scores.iterator();
    while (iterator.next()) |entry| {
        try query_cancel.check();
        const item = Ranked{ .id = entry.key_ptr.*, .score = entry.value_ptr.* };
        if (heap.count() < limit) {
            try heap.push(allocator, item);
        } else if (Ranked.order({}, item, heap.peek().?) == .gt) {
            _ = heap.pop();
            try heap.push(allocator, item);
        }
    }
    const ids = try allocator.alloc(i32, heap.count());
    var index = ids.len;
    while (heap.pop()) |item| {
        index -= 1;
        ids[index] = item.id;
    }
    return ids;
}

pub const AcousticEdge = struct {
    other_file_id: i32,
    score_ppm: u32,
    aligned: u32,
};

pub const AcousticGroupInfo = struct {
    group_id: i64,
    member_count: u32,
    confidence_ppm: u32,
};

pub fn replaceAcousticEdges(algorithm_id: i64, file_id: i32, edges: []const AcousticEdge) !void {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    try replaceAcousticEdgesLocked(algorithm_id, file_id, edges);
    try db.execLocked("COMMIT;");
}

fn replaceAcousticEdgesLocked(algorithm_id: i64, file_id: i32, edges: []const AcousticEdge) !void {
    const clear = try db.prepareLocked("DELETE FROM acoustic_edges WHERE algorithm_id=? AND (file_id_a=? OR file_id_b=?)");
    defer _ = c.sqlite3_finalize(clear);
    try db.bindInt64(clear, 1, algorithm_id);
    try db.bindInt(clear, 2, file_id);
    try db.bindInt(clear, 3, file_id);
    if (c.sqlite3_step(clear) != c.SQLITE_DONE) return error.DeleteFailed;
    const insert = try db.prepareLocked("INSERT OR REPLACE INTO acoustic_edges(algorithm_id,file_id_a,file_id_b,score_ppm,aligned) VALUES(?,?,?,?,?)");
    defer _ = c.sqlite3_finalize(insert);
    for (edges) |edge| {
        if (edge.other_file_id == file_id) continue;
        const a = @min(file_id, edge.other_file_id);
        const b = @max(file_id, edge.other_file_id);
        _ = c.sqlite3_reset(insert);
        _ = c.sqlite3_clear_bindings(insert);
        try db.bindInt64(insert, 1, algorithm_id);
        try db.bindInt(insert, 2, a);
        try db.bindInt(insert, 3, b);
        try db.bindInt64(insert, 4, edge.score_ppm);
        try db.bindInt64(insert, 5, edge.aligned);
        if (c.sqlite3_step(insert) != c.SQLITE_DONE) return error.InsertFailed;
    }
}

pub fn rebuildAcousticGroups(allocator: std.mem.Allocator, algorithm_id: i64) !void {
    db.lock();
    defer db.mutex.unlock();
    var ids: std.ArrayList(i32) = .empty;
    defer ids.deinit(allocator);
    const files_stmt = try db.prepareLocked("SELECT p.file_id FROM file_fingerprints p JOIN files f ON f.id=p.file_id AND f.content_hash=p.source_content_hash WHERE p.algorithm_id=? ORDER BY p.file_id");
    defer _ = c.sqlite3_finalize(files_stmt);
    try db.bindInt64(files_stmt, 1, algorithm_id);
    while (true) {
        const rc = c.sqlite3_step(files_stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        try ids.append(allocator, c.sqlite3_column_int(files_stmt, 0));
    }
    var by_id = std.AutoHashMap(i32, usize).init(allocator);
    defer by_id.deinit();
    const parents = try allocator.alloc(usize, ids.items.len);
    defer allocator.free(parents);
    for (ids.items, parents, 0..) |id, *parent, index| {
        parent.* = index;
        try by_id.put(id, index);
    }
    const edges_stmt = try db.prepareLocked("SELECT file_id_a,file_id_b,score_ppm FROM acoustic_edges WHERE algorithm_id=? ORDER BY file_id_a,file_id_b");
    defer _ = c.sqlite3_finalize(edges_stmt);
    try db.bindInt64(edges_stmt, 1, algorithm_id);
    while (true) {
        const rc = c.sqlite3_step(edges_stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const a = by_id.get(c.sqlite3_column_int(edges_stmt, 0)) orelse continue;
        const b = by_id.get(c.sqlite3_column_int(edges_stmt, 1)) orelse continue;
        unionAcoustic(parents, ids.items, a, b);
    }
    const counts = try allocator.alloc(u32, ids.items.len);
    defer allocator.free(counts);
    const confidence = try allocator.alloc(u32, ids.items.len);
    defer allocator.free(confidence);
    @memset(counts, 0);
    @memset(confidence, 0);
    for (0..ids.items.len) |index| counts[findAcousticRoot(parents, index)] += 1;
    _ = c.sqlite3_reset(edges_stmt);
    _ = c.sqlite3_clear_bindings(edges_stmt);
    try db.bindInt64(edges_stmt, 1, algorithm_id);
    while (true) {
        const rc = c.sqlite3_step(edges_stmt);
        if (rc == c.SQLITE_DONE) break;
        if (rc != c.SQLITE_ROW) return error.StepFailed;
        const a = by_id.get(c.sqlite3_column_int(edges_stmt, 0)) orelse continue;
        const root = findAcousticRoot(parents, a);
        const edge_score: u32 = @intCast(c.sqlite3_column_int64(edges_stmt, 2));
        confidence[root] = if (confidence[root] == 0) edge_score else @min(confidence[root], edge_score);
    }
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const clear_groups = try db.prepareLocked("DELETE FROM acoustic_groups WHERE algorithm_id=?");
    defer _ = c.sqlite3_finalize(clear_groups);
    try db.bindInt64(clear_groups, 1, algorithm_id);
    if (c.sqlite3_step(clear_groups) != c.SQLITE_DONE) return error.DeleteFailed;
    const insert_group = try db.prepareLocked("INSERT INTO acoustic_groups(algorithm_id,file_id,group_id,member_count,confidence_ppm) VALUES(?,?,?,?,?)");
    defer _ = c.sqlite3_finalize(insert_group);
    for (ids.items, 0..) |id, index| {
        const root = findAcousticRoot(parents, index);
        _ = c.sqlite3_reset(insert_group);
        _ = c.sqlite3_clear_bindings(insert_group);
        try db.bindInt64(insert_group, 1, algorithm_id);
        try db.bindInt(insert_group, 2, id);
        try db.bindInt(insert_group, 3, ids.items[root]);
        try db.bindInt64(insert_group, 4, counts[root]);
        try db.bindInt64(insert_group, 5, confidence[root]);
        if (c.sqlite3_step(insert_group) != c.SQLITE_DONE) return error.InsertFailed;
    }
    const clean_state = try db.prepareLocked("INSERT INTO acoustic_group_state(algorithm_id,dirty) VALUES(?,0) ON CONFLICT(algorithm_id) DO UPDATE SET dirty=0");
    defer _ = c.sqlite3_finalize(clean_state);
    try db.bindInt64(clean_state, 1, algorithm_id);
    if (c.sqlite3_step(clean_state) != c.SQLITE_DONE) return error.UpdateFailed;
    try db.execLocked("COMMIT;");
    if (builtin.is_test) acoustic_group_rebuild_serial +%= 1;
}

pub fn acousticGroupRebuildSerialForTests() u64 {
    db.lock();
    defer db.mutex.unlock();
    return acoustic_group_rebuild_serial;
}

fn findAcousticRoot(parents: []usize, start: usize) usize {
    var current = start;
    while (parents[current] != current) current = parents[current];
    var compress = start;
    while (parents[compress] != compress) {
        const next = parents[compress];
        parents[compress] = current;
        compress = next;
    }
    return current;
}

fn unionAcoustic(parents: []usize, ids: []const i32, a: usize, b: usize) void {
    const root_a = findAcousticRoot(parents, a);
    const root_b = findAcousticRoot(parents, b);
    if (root_a == root_b) return;
    if (ids[root_a] < ids[root_b]) parents[root_b] = root_a else parents[root_a] = root_b;
}

pub fn acousticGroupsDirty(algorithm_id: i64) !bool {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.cachedStmtLocked(.acoustic_groups_dirty, "SELECT dirty FROM acoustic_group_state WHERE algorithm_id=?");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt64(stmt, 1, algorithm_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return false;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return c.sqlite3_column_int(stmt, 0) != 0;
}

pub fn acousticGroupInfo(algorithm_id: i64, file_id: i32) !?AcousticGroupInfo {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.cachedStmtLocked(.acoustic_group_info, "SELECT g.group_id,g.member_count,g.confidence_ppm FROM acoustic_groups g JOIN acoustic_group_state s ON s.algorithm_id=g.algorithm_id AND s.dirty=0 WHERE g.algorithm_id=? AND g.file_id=?");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt64(stmt, 1, algorithm_id);
    try db.bindInt(stmt, 2, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return null;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return .{ .group_id = c.sqlite3_column_int64(stmt, 0), .member_count = @intCast(c.sqlite3_column_int64(stmt, 1)), .confidence_ppm = @intCast(c.sqlite3_column_int64(stmt, 2)) };
}

/// Batched lookup of reliable (`member_count > 1`, `confidence_ppm >= 120000`,
/// clean `acoustic_group_state`) family IDs for a bounded candidate set.
pub fn reliableAcousticGroupsForIds(allocator: std.mem.Allocator, ids: []const i32) !std.AutoHashMap(i32, i64) {
    return acousticGroupsForIds(allocator, ids, 120_000);
}

/// Batched lookup of multi-member clean acoustic groups for `ids` with
/// `confidence_ppm >= min_confidence_ppm`. Returns empty map if absent/dirty.
pub fn acousticGroupsForIds(allocator: std.mem.Allocator, ids: []const i32, min_confidence_ppm: u32) !std.AutoHashMap(i32, i64) {
    var groups = std.AutoHashMap(i32, i64).init(allocator);
    errdefer groups.deinit();
    if (ids.len == 0) return groups;
    db.lock();
    defer db.mutex.unlock();
    const alg_stmt = try db.prepareLocked("SELECT a.id FROM fingerprint_algorithms a JOIN acoustic_group_state s ON s.algorithm_id=a.id AND s.dirty=0 WHERE a.algorithm_key=?");
    defer _ = c.sqlite3_finalize(alg_stmt);
    try db.bindText(alg_stmt, 1, fingerprint.ALGORITHM_KEY);
    if (c.sqlite3_step(alg_stmt) != c.SQLITE_ROW) return groups;
    const algorithm_id = c.sqlite3_column_int64(alg_stmt, 0);

    const CHUNK = 64;
    var offset: usize = 0;
    while (offset < ids.len) : (offset += CHUNK) {
        try query_cancel.check();
        const batch = ids[offset..@min(offset + CHUNK, ids.len)];
        var sql_buf: [512]u8 = undefined;
        var pos: usize = 0;
        const prefix = "SELECT file_id,group_id FROM acoustic_groups WHERE algorithm_id=? AND member_count>1 AND confidence_ppm>=? AND file_id IN (";
        @memcpy(sql_buf[pos..][0..prefix.len], prefix);
        pos += prefix.len;
        for (0..batch.len) |i| {
            if (i > 0) {
                sql_buf[pos] = ',';
                pos += 1;
            }
            sql_buf[pos] = '?';
            pos += 1;
        }
        sql_buf[pos] = ')';
        pos += 1;
        sql_buf[pos] = 0;
        const stmt = try db.prepareLocked(sql_buf[0..pos :0]);
        defer _ = c.sqlite3_finalize(stmt);
        try db.bindInt64(stmt, 1, algorithm_id);
        try db.bindInt64(stmt, 2, min_confidence_ppm);
        for (batch, 0..) |id, i| try db.bindInt(stmt, @intCast(i + 3), id);
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            try groups.put(c.sqlite3_column_int(stmt, 0), c.sqlite3_column_int64(stmt, 1));
        }
    }
    return groups;
}

pub fn candidatesForIds(allocator: std.mem.Allocator, ids: []const i32) ![]Candidate {
    if (ids.len == 0) return allocator.alloc(Candidate, 0);
    db.lock();
    defer db.mutex.unlock();
    var rows: std.ArrayList(Candidate) = .empty;
    errdefer rows.deinit(allocator);
    try rows.ensureTotalCapacity(allocator, ids.len);

    const CHUNK = 64;
    // A chunk of rows exceeds 200 KiB, too large for small host worker stacks.
    const chunk_rows = try allocator.alloc(Candidate, @min(CHUNK, ids.len));
    defer allocator.free(chunk_rows);
    var chunk_present: [CHUNK]bool = undefined;
    var offset: usize = 0;
    while (offset < ids.len) : (offset += CHUNK) {
        try query_cancel.check();
        const batch = ids[offset..@min(offset + CHUNK, ids.len)];
        @memset(chunk_present[0..batch.len], false);
        var sql_buf: [512]u8 = undefined;
        var pos: usize = 0;
        const prefix = "SELECT id,folder_id,path,name,duration_ms,content_hash FROM files WHERE id IN (";
        @memcpy(sql_buf[pos..][0..prefix.len], prefix);
        pos += prefix.len;
        for (0..batch.len) |i| {
            if (i > 0) {
                sql_buf[pos] = ',';
                pos += 1;
            }
            sql_buf[pos] = '?';
            pos += 1;
        }
        sql_buf[pos] = ')';
        pos += 1;
        sql_buf[pos] = 0;
        const stmt = try db.prepareLocked(sql_buf[0..pos :0]);
        defer _ = c.sqlite3_finalize(stmt);
        for (batch, 0..) |id, i| try db.bindInt(stmt, @intCast(i + 1), id);
        while (true) {
            const rc = c.sqlite3_step(stmt);
            if (rc == c.SQLITE_DONE) break;
            if (rc != c.SQLITE_ROW) return error.StepFailed;
            const file_id = c.sqlite3_column_int(stmt, 0);
            var row = Candidate{};
            row.file_id = file_id;
            row.folder_id = c.sqlite3_column_int(stmt, 1);
            db.copyText(stmt, 2, &row.path);
            db.copyText(stmt, 3, &row.name);
            row.duration_ms = c.sqlite3_column_int(stmt, 4);
            row.content_hash = c.sqlite3_column_int64(stmt, 5);
            for (batch, 0..) |wanted_id, idx| {
                if (wanted_id == file_id and !chunk_present[idx]) {
                    chunk_rows[idx] = row;
                    chunk_present[idx] = true;
                    break;
                }
            }
        }
        for (0..batch.len) |idx| {
            if (chunk_present[idx]) rows.appendAssumeCapacity(chunk_rows[idx]);
        }
    }
    return rows.toOwnedSlice(allocator);
}

pub fn fingerprintStatus(algorithm_id: i64) !FingerprintStatus {
    db.lock();
    defer db.mutex.unlock();
    return fingerprintStatusLocked(algorithm_id);
}

/// Caller holds `db.mutex`.
pub fn fingerprintStatusLocked(algorithm_id: i64) !FingerprintStatus {
    const stmt = try db.cachedStmtLocked(.fingerprint_status, "SELECT a.document_count,a.failed_count,c.file_count FROM fingerprint_algorithms a CROSS JOIN catalog_stats c WHERE a.id=? AND c.singleton=1");
    defer db.releaseCachedStmt(stmt);
    try db.bindInt64(stmt, 1, algorithm_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.StepFailed;
    const indexed = c.sqlite3_column_int64(stmt, 0);
    const failed = c.sqlite3_column_int64(stmt, 1);
    return .{ .indexed = indexed, .failed = failed, .pending = c.sqlite3_column_int64(stmt, 2) - indexed - failed };
}
