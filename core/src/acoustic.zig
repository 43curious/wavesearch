const std = @import("std");
const db = @import("db.zig");
const fingerprint = @import("fingerprint.zig");
const semantic = @import("semantic.zig");
const clap_provider = @import("clap_provider.zig");
const cancellation = @import("cancellation.zig");
const ranking = @import("ranking.zig");
const clap_audio = @import("clap_audio.zig");
const host_audio = @import("host_audio.zig");
const query_cancel = @import("query.zig");
const sync = @import("sync.zig");
const types = @import("types.zig");
const workers = @import("workers.zig");

const CANDIDATE_LIMIT: usize = 128;
const EDGE_CANDIDATE_LIMIT: usize = 1024;
/// Weakest alignment shown in find-similar results, and the stronger one
/// stored as a duplicate edge (`fingerprint.Match.highConfidence`).
const SEARCH_FLOOR = fingerprint.MatchFloor{ .aligned = 3, .score_ppm = 30_000 };
const EDGE_FLOOR = fingerprint.MatchFloor{ .aligned = 6, .score_ppm = 120_000 };
const RRF_SCALE: u64 = 1_000_000_000;
const RRF_OFFSET: u64 = 60;
/// Bounded maintenance rebuild interval so long refinement runs surface groups
/// periodically without rebuilding on every file or empty folder turn.
pub const MAINTENANCE_REBUILD_INTERVAL: u32 = 256;

var publish_mutex: sync.Mutex = .{};
var publications_since_rebuild = std.atomic.Value(u32).init(0);

pub const IndexResult = struct { successful: usize = 0, failed: usize = 0 };

pub const SearchResult = struct {
    candidate: types.WSResult,
    fingerprint_score_ppm: u32 = 0,
    fingerprint_votes: u32 = 0,
    offset_frames: i32 = 0,
    embedding_rank: ?usize = null,
    fused_score: u64 = 0,
    group_id: i64 = 0,
};

pub const GroupInfo = struct {
    group_id: i64,
    member_count: u32,
    confidence_ppm: u32,
};

pub fn indexPending(allocator: std.mem.Allocator, folder_id: ?i32, max_files: usize) !IndexResult {
    return indexPendingExpected(allocator, folder_id, max_files, cancellation.currentGeneration());
}

pub fn indexPendingExpected(allocator: std.mem.Allocator, folder_id: ?i32, max_files: usize, expected_generation: u64) !IndexResult {
    const cancel = cancellation.beginExpected(expected_generation);
    defer cancellation.end();
    if (cancel.isCancelled()) return error.Cancelled;
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    var result = IndexResult{};
    var cursor: i32 = 0;
    while (max_files == 0 or result.successful + result.failed < max_files) {
        if (cancel.isCancelled()) return error.Cancelled;
        const batch_size = if (max_files == 0) @as(usize, 16) else @min(max_files - result.successful - result.failed, 16);
        // With host decoding, compressed files wait for the host instead of
        // failing here; they stay pending, so groups rebuild after them.
        const formats: db.embeddings.PendingFormats = if (host_audio.enabled()) .built_in else .all;
        const files = try db.fingerprints.pendingFingerprintFilesAfter(allocator, algorithm_id, folder_id, batch_size, cursor, formats);
        defer db.embeddings.freePendingSemanticFiles(allocator, files);
        if (files.len == 0) break;
        cursor = files[files.len - 1].id;
        var batch = Batch{ .allocator = allocator, .algorithm_id = algorithm_id, .folder_id = folder_id, .cancel = cancel, .files = files };
        try workers.forEach(workers.count(files.len), files.len, &batch, Batch.index);
        result.successful += batch.successful.load(.acquire);
        result.failed += batch.failed.load(.acquire);
    }
    // Bounded background calls leave dirty groups hidden until all catalog
    // queues drain or the bounded maintenance interval is reached.
    if (max_files == 0) {
        if (result.successful > 0 or try db.fingerprints.acousticGroupsDirty(algorithm_id)) {
            try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
            publications_since_rebuild.store(0, .release);
        }
    } else try rebuildGroupsIfDrained(allocator, algorithm_id);
    return result;
}

const Batch = struct {
    allocator: std.mem.Allocator,
    algorithm_id: i64,
    folder_id: ?i32,
    cancel: cancellation.Token,
    files: []const db.embeddings.PendingSemanticFile,
    successful: std.atomic.Value(usize) = .init(0),
    failed: std.atomic.Value(usize) = .init(0),

    fn index(self: *Batch, position: usize) anyerror!void {
        const file = self.files[position];
        if (self.cancel.isCancelled()) return error.Cancelled;
        db.captureMoveIdentity(file.id, file.source_content_hash, self.cancel) catch |err| {
            if (err == error.Cancelled) return err;
            // A proof is optional for indexing; unreadable or legacy sources
            // retain the established decode/failure path and cannot move-match.
        };
        // When CLAP is loaded and this file also awaits an embedding, share
        // one file open and decode pass for both fingerprint and CLAP windows.
        var provider_ref = clap_provider.acquire();
        defer if (provider_ref) |*ref| ref.release();
        if (provider_ref) |ref| {
            if (db.embeddings.isFilePendingForModel(ref.provider.model_id, file.id) catch false) return self.indexWithEmbedding(file, ref.provider);
        }
        const landmarks = fingerprint.fromFile(self.allocator, sync.blockingIo(), file.path) catch |err| return self.fail(file, err);
        defer self.allocator.free(landmarks);
        try self.publish(file, landmarks);
    }

    fn indexWithEmbedding(self: *Batch, file: db.embeddings.PendingSemanticFile, provider: *clap_provider.Provider) !void {
        defer clap_provider.releaseAudioIfDrained(provider);
        var shared = clap_audio.CoreSharedDecoder.initFile(self.allocator, sync.blockingIo(), file.path, true, true) catch |err| return self.fail(file, err);
        defer shared.deinit();
        var analyzer: ?fingerprint.Analyzer = if (shared.fingerprint_limit == null) fingerprint.Analyzer.init(self.allocator) else null;
        defer if (analyzer) |*a| a.deinit();
        var buffer: [4096]f32 = undefined;
        while (true) {
            if (self.cancel.isCancelled()) return error.Cancelled;
            const more = shared.step() catch |err| return self.fail(file, err);
            if (analyzer) |*a| while (true) {
                const n = shared.stream.nextFingerprint(&buffer) catch |err| return self.fail(file, err);
                if (n == 0) break;
                try a.push(buffer[0..n]);
            };
            if (!more) break;
        }
        if (analyzer) |*a| {
            if (a.finish()) |landmarks| {
                defer self.allocator.free(landmarks);
                try self.publish(file, landmarks);
            } else |err| try self.fail(file, err);
        } else try self.fail(file, shared.fingerprint_limit.?);
        // Publish CLAP embedding from the already-rendered windows; an
        // inference failure leaves the file pending for semantic retry.
        if (self.cancel.isCancelled()) return;
        var windows = shared.stream.windowReader() catch return;
        var embedding: [512]f32 = undefined;
        provider.embedAudioReader(&windows, self.cancel, &embedding) catch |err| return if (err == error.Cancelled) err else {};
        db.embeddings.upsertSemanticEmbeddingForModel(self.allocator, provider.model_id, file.id, file.source_content_hash, &embedding) catch |err| switch (err) {
            error.StaleContentHash, error.FileNotFound => {},
            else => return err,
        };
    }

    fn publish(self: *Batch, file: db.embeddings.PendingSemanticFile, landmarks: []const fingerprint.Landmark) !void {
        if (self.cancel.isCancelled()) return error.Cancelled;
        if (try publishLandmarks(self.allocator, self.algorithm_id, file.id, file.source_content_hash, landmarks, self.folder_id, self.cancel)) _ = self.successful.fetchAdd(1, .acq_rel);
    }

    /// Records defects of the audio itself. Anything else ends the call and
    /// leaves the file pending for a retry.
    fn fail(self: *Batch, file: db.embeddings.PendingSemanticFile, err: anyerror) !void {
        if (!isTerminalAudioError(err)) return err;
        try db.fingerprints.recordFingerprintFailure(self.algorithm_id, file.id, file.source_content_hash, "decode", @errorName(err));
        _ = self.failed.fetchAdd(1, .acq_rel);
    }
};

/// Publishes a file's landmarks with its verified duplicate edges. Returns
/// false when the file changed or vanished, leaving it pending. Publications
/// are serialized: two duplicates published at once would miss each other.
pub fn publishLandmarks(allocator: std.mem.Allocator, algorithm_id: i64, file_id: i32, source_content_hash: i64, landmarks: []const fingerprint.Landmark, folder_id: ?i32, cancel: cancellation.Token) !bool {
    const blob = try fingerprint.serialize(allocator, landmarks);
    defer allocator.free(blob);
    publish_mutex.lock();
    defer publish_mutex.unlock();
    const selected = try fingerprint.selectors(allocator, landmarks);
    defer allocator.free(selected);
    const scored = try scoreLandmarks(allocator, algorithm_id, landmarks, selected, folder_id, EDGE_CANDIDATE_LIMIT, EDGE_FLOOR);
    defer allocator.free(scored);
    var edges: std.ArrayList(db.fingerprints.AcousticEdge) = .empty;
    defer edges.deinit(allocator);
    for (scored) |item| {
        if (item.id == file_id) continue;
        try edges.append(allocator, .{
            .other_file_id = item.id,
            .score_ppm = item.match.score_ppm,
            .aligned = item.match.aligned,
        });
    }
    if (cancel.isCancelled()) return error.Cancelled;
    db.fingerprints.upsertFingerprintWithEdges(algorithm_id, file_id, source_content_hash, blob, selected, edges.items) catch |err| {
        if (err == error.StaleContentHash or err == error.FileNotFound) return false;
        return err;
    };
    _ = publications_since_rebuild.fetchAdd(1, .acq_rel);
    return true;
}

/// Rebuilds hidden duplicate groups once no file in the catalog awaits a
/// fingerprint, or when the bounded maintenance publication interval is met.
pub fn rebuildGroupsIfDrained(allocator: std.mem.Allocator, algorithm_id: i64) !void {
    if (!try db.fingerprints.acousticGroupsDirty(algorithm_id)) return;
    if (publications_since_rebuild.load(.acquire) < MAINTENANCE_REBUILD_INTERVAL) {
        const pending = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm_id, null, 1);
        defer db.embeddings.freePendingSemanticFiles(allocator, pending);
        if (pending.len != 0) return;
    }
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    publications_since_rebuild.store(0, .release);
}

/// Rebuilds hidden duplicate groups whenever the dirty flag is set, even if an
/// offline library still has pending files. Returns true if a rebuild ran.
pub fn rebuildGroupsIfDirty(allocator: std.mem.Allocator) !bool {
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    if (!try db.fingerprints.acousticGroupsDirty(algorithm_id)) return false;
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    publications_since_rebuild.store(0, .release);
    return true;
}

pub fn searchPcm(allocator: std.mem.Allocator, samples: []const f32, frames: usize, channels: u16, sample_rate: u32, folder_id: ?i32, max: usize) ![]SearchResult {
    try query_cancel.check();
    if (max == 0) return allocator.alloc(SearchResult, 0);
    const canonical = try clap_audio.canonicalizeInterleavedPcm(allocator, samples, frames, channels, sample_rate);
    defer allocator.free(canonical);
    try query_cancel.check();
    const landmarks = try fingerprint.fromSamples(allocator, canonical);
    defer allocator.free(landmarks);

    var embedding_buf: [512]f32 = undefined;
    var query_embedding: ?[]const f32 = null;
    var provider_ref = if (clap_provider.canSearch()) clap_provider.acquire() else null;
    if (provider_ref) |*provider| {
        defer provider.release();
        var stream = clap_audio.PcmStream.init(allocator, frames, channels, sample_rate, false, true) catch |err| switch (err) {
            error.Cancelled => return err,
            else => null,
        };
        if (stream) |*s| {
            defer s.deinit();
            const chunk_samples: usize = 32_768 * @as(usize, channels);
            var offset: usize = 0;
            var push_ok = true;
            while (offset < samples.len) {
                try query_cancel.check();
                const end = @min(samples.len, offset + chunk_samples);
                s.push(samples[offset..end]) catch |err| {
                    if (err == error.Cancelled) return err;
                    push_ok = false;
                    break;
                };
                offset = end;
            }
            if (push_ok) {
                if (s.windowReader()) |windows_val| {
                    var windows = windows_val;
                    if (provider.provider.embedAudioReader(&windows, null, &embedding_buf)) {
                        query_embedding = &embedding_buf;
                    } else |err| {
                        if (err == error.Cancelled) return err;
                    }
                } else |err| {
                    if (err == error.Cancelled) return err;
                }
            }
        }
    }
    return fuseSearch(allocator, landmarks, query_embedding, folder_id, max);
}

pub fn searchPath(allocator: std.mem.Allocator, path: []const u8, folder_id: ?i32, max: usize) ![]SearchResult {
    if (max == 0) return allocator.alloc(SearchResult, 0);
    const io = sync.blockingIo();
    const landmarks = try fingerprint.fromFile(allocator, io, path);
    defer allocator.free(landmarks);
    return searchWithLandmarksAndPath(allocator, landmarks, path, folder_id, max);
}

/// Reuses a catalog file's stored current-algorithm fingerprint and/or active
/// semantic embedding without opening source audio or running CLAP inference.
/// Returns `null` when neither analysis is stored yet so callers can fall back.
pub fn searchByFileId(allocator: std.mem.Allocator, file_id: i32, folder_id: ?i32, max: usize) !?[]SearchResult {
    try query_cancel.check();
    if (max == 0) return try allocator.alloc(SearchResult, 0);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    var stored_fp = try db.fingerprints.loadFingerprint(allocator, algorithm_id, file_id);
    defer if (stored_fp) |*fp| fp.deinit(allocator);
    const stored_emb = try db.embeddings.loadActiveEmbeddingForFile(allocator, file_id);
    defer if (stored_emb) |emb| allocator.free(emb);
    if (stored_fp == null and stored_emb == null) return null;

    const landmarks = if (stored_fp) |fp| try fingerprint.deserialize(allocator, fp.landmarks) else null;
    defer if (landmarks) |lm| allocator.free(lm);
    return try fuseSearch(allocator, landmarks, stored_emb, folder_id, max);
}

const ScoredLandmark = struct { id: i32, source_hash: i64, match: fingerprint.Match };

/// Candidates shared by a few threads, each taking the next batch.
const Scoring = struct {
    const BATCH = 8;

    allocator: std.mem.Allocator,
    algorithm_id: i64,
    landmarks: []const fingerprint.Landmark,
    ids: []const i32,
    floor: fingerprint.MatchFloor,
    request: ?*query_cancel.Request,
    next: std.atomic.Value(usize) = .init(0),
    mutex: sync.Mutex = .{},
    scored: std.ArrayList(ScoredLandmark) = .empty,

    fn work(self: *Scoring, _: usize) anyerror!void {
        // Other threads observe the caller's request too.
        const previous = query_cancel.current;
        query_cancel.current = self.request;
        defer query_cancel.current = previous;
        var scratch = try fingerprint.CompareScratch.init(self.allocator, self.landmarks);
        defer scratch.deinit();
        while (true) {
            const start = self.next.fetchAdd(BATCH, .acq_rel);
            if (start >= self.ids.len) return;
            const batch = try db.fingerprints.loadFingerprintBatch(self.allocator, self.algorithm_id, self.ids[start..@min(self.ids.len, start + BATCH)]);
            defer {
                for (batch) |stored| self.allocator.free(stored.landmarks);
                self.allocator.free(batch);
            }
            for (batch) |stored| {
                try query_cancel.check();
                const reference = try fingerprint.deserialize(self.allocator, stored.landmarks);
                defer self.allocator.free(reference);
                const match = try scratch.compare(reference, self.floor);
                if (match.aligned < self.floor.aligned or match.score_ppm < self.floor.score_ppm) continue;
                self.mutex.lock();
                defer self.mutex.unlock();
                try self.scored.append(self.allocator, .{ .id = stored.file_id, .source_hash = stored.source_content_hash, .match = match });
            }
        }
    }
};

fn scoreLandmarks(
    allocator: std.mem.Allocator,
    algorithm_id: i64,
    landmarks: []const fingerprint.Landmark,
    selected: []const u32,
    folder_id: ?i32,
    candidate_limit: usize,
    floor: fingerprint.MatchFloor,
) ![]ScoredLandmark {
    const ids = try db.fingerprints.fingerprintCandidateIds(allocator, algorithm_id, selected, folder_id, candidate_limit);
    defer allocator.free(ids);

    var scoring = Scoring{ .allocator = allocator, .algorithm_id = algorithm_id, .landmarks = landmarks, .ids = ids, .floor = floor, .request = query_cancel.current };
    defer scoring.scored.deinit(allocator);
    // A short candidate list is done before another thread would start.
    const threads = workers.count(ids.len / 64 + 1);
    try workers.forEach(threads, threads, &scoring, Scoring.work);
    const scored = &scoring.scored;
    std.mem.sort(ScoredLandmark, scored.items, {}, struct {
        fn lessThan(_: void, a: ScoredLandmark, b: ScoredLandmark) bool {
            const ah = a.match.highConfidence();
            const bh = b.match.highConfidence();
            if (ah != bh) return ah;
            if (a.match.score_ppm != b.match.score_ppm) return a.match.score_ppm > b.match.score_ppm;
            if (a.match.aligned != b.match.aligned) return a.match.aligned > b.match.aligned;
            return a.id < b.id;
        }
    }.lessThan);
    return scored.toOwnedSlice(allocator);
}

pub fn searchLandmarks(allocator: std.mem.Allocator, landmarks: []const fingerprint.Landmark, folder_id: ?i32, limit: usize) ![]SearchResult {
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const selected = try fingerprint.selectors(allocator, landmarks);
    defer allocator.free(selected);
    const candidate_limit = @min(EDGE_CANDIDATE_LIMIT, @max(limit * 8, @as(usize, 32)));
    const scored = try scoreLandmarks(allocator, algorithm_id, landmarks, selected, folder_id, candidate_limit, SEARCH_FLOOR);
    defer allocator.free(scored);
    const count = @min(limit, scored.len);
    const ranked_ids = try allocator.alloc(i32, count);
    defer allocator.free(ranked_ids);
    for (scored[0..count], ranked_ids) |item, *id| id.* = item.id;
    const candidates = try db.fingerprints.candidatesForIds(allocator, ranked_ids);
    defer allocator.free(candidates);
    var by_id = std.AutoHashMap(i32, struct { match: fingerprint.Match, rank: usize, source_hash: i64 }).init(allocator);
    defer by_id.deinit();
    for (scored[0..count], 0..) |item, rank| try by_id.put(item.id, .{ .match = item.match, .rank = rank, .source_hash = item.source_hash });
    var group_by_id = try db.fingerprints.acousticGroupsForIds(allocator, ranked_ids, 0);
    defer group_by_id.deinit();
    const results = try allocator.alloc(SearchResult, candidates.len);
    errdefer allocator.free(results);
    for (candidates, results) |candidate, *result| {
        try query_cancel.check();
        const item = by_id.get(candidate.file_id) orelse return error.ConcurrentCandidateChange;
        if (candidate.content_hash != item.source_hash) return error.ConcurrentCandidateChange;
        const group_id = if (item.match.highConfidence()) (group_by_id.get(candidate.file_id) orelse 0) else 0;
        result.* = .{
            .candidate = candidate,
            .fingerprint_score_ppm = item.match.score_ppm,
            .fingerprint_votes = item.match.aligned,
            .offset_frames = item.match.offset_frames,
            .fused_score = ranking.fingerprintConfidence(item.match.score_ppm, item.match.aligned) * 2 + reciprocalRank(item.rank),
            .group_id = group_id,
        };
    }
    return results;
}

fn searchWithLandmarksAndPath(allocator: std.mem.Allocator, landmarks: []const fingerprint.Landmark, path: []const u8, folder_id: ?i32, max: usize) ![]SearchResult {
    var embedding_buf: [512]f32 = undefined;
    var query_embedding: ?[]const f32 = null;
    var provider_ref = if (clap_provider.canSearch()) clap_provider.acquire() else null;
    if (provider_ref) |*provider| {
        defer provider.release();
        try provider.provider.embedAudio(path, &embedding_buf);
        query_embedding = &embedding_buf;
    }
    return fuseSearch(allocator, landmarks, query_embedding, folder_id, max);
}

/// Shared acoustic + semantic RRF fusion used by file, PCM, and catalog-ID example searches.
pub fn fuseSearch(
    allocator: std.mem.Allocator,
    landmarks: ?[]const fingerprint.Landmark,
    query_embedding: ?[]const f32,
    folder_id: ?i32,
    max: usize,
) ![]SearchResult {
    var by_id = std.AutoHashMap(i32, usize).init(allocator);
    defer by_id.deinit();
    var fused: std.ArrayList(SearchResult) = .empty;
    defer fused.deinit(allocator);

    if (landmarks) |lm| {
        const acoustic_results = try searchLandmarks(allocator, lm, folder_id, CANDIDATE_LIMIT);
        defer allocator.free(acoustic_results);
        for (acoustic_results) |result| {
            try by_id.put(result.candidate.file_id, fused.items.len);
            try fused.append(allocator, result);
        }
    }

    if (query_embedding) |embedding| {
        if (try semantic.topK(allocator, embedding, .{ .folder_id = folder_id }, CANDIDATE_LIMIT)) |retrieval| {
            defer allocator.free(retrieval.matches);
            const semantic_ids = try allocator.alloc(i32, retrieval.matches.len);
            defer allocator.free(semantic_ids);
            for (retrieval.matches, semantic_ids) |item, *id| id.* = item.file_id;
            const candidates = try db.embeddings.candidatesForSemanticIds(allocator, semantic_ids, retrieval.model_id, retrieval.connection_serial);
            defer allocator.free(candidates);
            const SemanticRank = struct { rank: usize, score: f32, source_hash: i64 };
            var ranks = std.AutoHashMap(i32, SemanticRank).init(allocator);
            defer ranks.deinit();
            for (retrieval.matches, 0..) |item, rank| try ranks.put(item.file_id, .{ .rank = rank, .score = item.score, .source_hash = item.source_content_hash });
            for (candidates) |candidate| {
                const semantic_rank = ranks.get(candidate.file_id) orelse continue;
                if (candidate.content_hash != semantic_rank.source_hash or ranking.semanticConfidence(semantic_rank.score) == 0) continue;
                if (by_id.get(candidate.file_id)) |index| {
                    fused.items[index].embedding_rank = semantic_rank.rank;
                    fused.items[index].fused_score += ranking.semanticConfidence(semantic_rank.score);
                } else {
                    try by_id.put(candidate.file_id, fused.items.len);
                    try fused.append(allocator, .{
                        .candidate = .{
                            .file_id = candidate.file_id,
                            .folder_id = candidate.folder_id,
                            .path = candidate.path,
                            .name = candidate.name,
                            .duration_ms = candidate.duration_ms,
                            .content_hash = candidate.content_hash,
                        },
                        .embedding_rank = semantic_rank.rank,
                        .fused_score = ranking.semanticConfidence(semantic_rank.score),
                    });
                }
            }
        }
    }

    try query_cancel.check();
    // Sort lightweight 8-byte indices instead of swapping 1.3 KB SearchResult
    // structs, keeping both stack usage and memory bandwidth minimal.
    const order = try allocator.alloc(usize, fused.items.len);
    defer allocator.free(order);
    for (order, 0..) |*slot, i| slot.* = i;
    std.sort.heap(usize, order, fused.items, struct {
        fn lessThan(items: []const SearchResult, ai: usize, bi: usize) bool {
            const a = &items[ai];
            const b = &items[bi];
            const af = a.fingerprint_score_ppm >= 120_000 and a.fingerprint_votes >= 6;
            const bf = b.fingerprint_score_ppm >= 120_000 and b.fingerprint_votes >= 6;
            if (af != bf) return af;
            if (a.fused_score != b.fused_score) return a.fused_score > b.fused_score;
            if (a.fingerprint_score_ppm != b.fingerprint_score_ppm) return a.fingerprint_score_ppm > b.fingerprint_score_ppm;
            return a.candidate.file_id < b.candidate.file_id;
        }
    }.lessThan);
    const out_count = @min(max, order.len);
    const out = try allocator.alloc(SearchResult, out_count);
    for (order[0..out_count], out) |idx, *dst| dst.* = fused.items[idx];
    return out;
}

pub fn groupInfo(allocator: std.mem.Allocator, file_id: i32) !?GroupInfo {
    _ = allocator;
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const group = (try db.fingerprints.acousticGroupInfo(algorithm_id, file_id)) orelse return null;
    return .{ .group_id = group.group_id, .member_count = group.member_count, .confidence_ppm = group.confidence_ppm };
}

pub fn rebuildGroups(allocator: std.mem.Allocator) !void {
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    publications_since_rebuild.store(0, .release);
}

pub fn status() !db.fingerprints.FingerprintStatus {
    db.lock();
    defer db.mutex.unlock();
    return statusLocked();
}

/// Caller holds `db.mutex`.
pub fn statusLocked() !db.fingerprints.FingerprintStatus {
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithmLocked(fingerprint.ALGORITHM_KEY);
    return db.fingerprints.fingerprintStatusLocked(algorithm_id);
}

fn reciprocalRank(rank: usize) u64 {
    return RRF_SCALE / (RRF_OFFSET + @as(u64, @intCast(rank)) + 1);
}

pub fn isTerminalAudioError(err: anyerror) bool {
    return clap_audio.isTerminalDecodeError(err) or switch (err) {
        error.AudioTooShortForFingerprint,
        error.InsufficientFingerprintDetail,
        error.FingerprintTooLarge,
        error.FingerprintDurationLimit,
        => true,
        else => false,
    };
}
