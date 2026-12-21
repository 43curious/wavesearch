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

const CANDIDATE_LIMIT: usize = 128;
const EDGE_CANDIDATE_LIMIT: usize = 1024;
const RRF_SCALE: u64 = 1_000_000_000;
const RRF_OFFSET: u64 = 60;
/// Bounded maintenance rebuild interval so long refinement runs surface groups
/// periodically without rebuilding on every file or empty folder turn.
pub const MAINTENANCE_REBUILD_INTERVAL: u32 = 256;

var publications_since_rebuild = std.atomic.Value(u32).init(0);

pub const IndexResult = struct { successful: usize = 0, failed: usize = 0 };

pub const SearchResult = struct {
    candidate: db.Candidate,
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
    var groups_dirty = false;
    var remaining = max_files;
    const io = sync.blockingIo();
    while (max_files == 0 or remaining > 0) {
        if (cancel.isCancelled()) return error.Cancelled;
        const batch_size = if (max_files == 0) @as(usize, 16) else @min(remaining, 16);
        // With host decoding, compressed files wait for the host instead of
        // failing here; they stay pending, so groups rebuild after them.
        const formats: db.embeddings.PendingFormats = if (host_audio.enabled()) .built_in else .all;
        const files = try db.fingerprints.pendingFingerprintFilesAfter(allocator, algorithm_id, folder_id, batch_size, cursor, formats);
        defer db.embeddings.freePendingSemanticFiles(allocator, files);
        if (files.len == 0) break;
        cursor = files[files.len - 1].id;
        for (files) |file| {
            if (cancel.isCancelled()) return error.Cancelled;
            db.captureMoveIdentity(file.id, file.source_content_hash, cancel) catch |err| {
                if (err == error.Cancelled) return err;
                // A proof is optional for indexing; unreadable or legacy sources
                // retain the established decode/failure path and cannot move-match.
            };
            // When CLAP is loaded and this file also awaits an embedding, share
            // one file open and decode pass for both fingerprint and CLAP windows.
            var provider_ref = clap_provider.acquire();
            defer if (provider_ref) |*ref| ref.release();
            const also_semantic = if (provider_ref) |ref|
                (db.embeddings.isFilePendingForModel(ref.provider.model_id, file.id) catch false)
            else
                false;
            if (also_semantic) {
                const provider = provider_ref.?.provider;
                defer clap_provider.releaseAudioIfDrained(provider);
                var shared = clap_audio.CoreSharedDecoder.initFile(allocator, io, file.path, true, true) catch |err| {
                    if (!isTerminalAudioError(err)) return err;
                    try db.fingerprints.recordFingerprintFailure(algorithm_id, file.id, file.source_content_hash, "decode", @errorName(err));
                    result.failed += 1;
                    if (max_files != 0) remaining -= 1;
                    continue;
                };
                defer shared.deinit();
                var fp_analyzer: ?fingerprint.Analyzer = if (shared.fingerprint_limit == null) fingerprint.Analyzer.init(allocator) else null;
                defer if (fp_analyzer) |*a| a.deinit();
                var fp_buf: [4096]f32 = undefined;
                var decode_err: ?anyerror = null;
                while (true) {
                    if (cancel.isCancelled()) return error.Cancelled;
                    const more = shared.step() catch |err| {
                        decode_err = err;
                        break;
                    };
                    if (fp_analyzer) |*a| {
                        while (true) {
                            const n = shared.stream.nextFingerprint(&fp_buf) catch |err| {
                                decode_err = err;
                                break;
                            };
                            if (n == 0) break;
                            try a.push(fp_buf[0..n]);
                        }
                    }
                    if (decode_err != null or !more) break;
                }
                if (decode_err) |err| {
                    if (!isTerminalAudioError(err)) return err;
                    try db.fingerprints.recordFingerprintFailure(algorithm_id, file.id, file.source_content_hash, "decode", @errorName(err));
                    result.failed += 1;
                    if (max_files != 0) remaining -= 1;
                    continue;
                }
                if (cancel.isCancelled()) return error.Cancelled;
                if (fp_analyzer) |*a| {
                    if (a.finish()) |landmarks| {
                        defer allocator.free(landmarks);
                        if (try publishLandmarks(allocator, algorithm_id, file.id, file.source_content_hash, landmarks, folder_id, cancel)) {
                            groups_dirty = true;
                            result.successful += 1;
                            if (max_files != 0) remaining -= 1;
                        }
                    } else |err| {
                        if (!isTerminalAudioError(err)) return err;
                        try db.fingerprints.recordFingerprintFailure(algorithm_id, file.id, file.source_content_hash, "decode", @errorName(err));
                        result.failed += 1;
                        if (max_files != 0) remaining -= 1;
                    }
                } else {
                    try db.fingerprints.recordFingerprintFailure(algorithm_id, file.id, file.source_content_hash, "decode", @errorName(shared.fingerprint_limit.?));
                    result.failed += 1;
                    if (max_files != 0) remaining -= 1;
                }
                // Publish CLAP embedding from the already-rendered windows; an
                // inference failure leaves the file pending for semantic retry.
                if (!cancel.isCancelled()) {
                    if (shared.stream.windowReader()) |w_val| {
                        var windows = w_val;
                        var embedding: [512]f32 = undefined;
                        if (provider.embedAudioReader(&windows, cancel, &embedding)) {
                            db.embeddings.upsertSemanticEmbeddingForModel(allocator, provider.model_id, file.id, file.source_content_hash, &embedding) catch |err| switch (err) {
                                error.StaleContentHash, error.FileNotFound => {},
                                else => return err,
                            };
                        } else |err| {
                            if (err == error.Cancelled) return err;
                        }
                    } else |_| {}
                }
                continue;
            }
            const landmarks = fingerprint.fromFile(allocator, io, file.path) catch |err| {
                if (!isTerminalAudioError(err)) return err;
                try db.fingerprints.recordFingerprintFailure(algorithm_id, file.id, file.source_content_hash, "decode", @errorName(err));
                result.failed += 1;
                if (max_files != 0) remaining -= 1;
                continue;
            };
            defer allocator.free(landmarks);
            if (cancel.isCancelled()) return error.Cancelled;
            if (!try publishLandmarks(allocator, algorithm_id, file.id, file.source_content_hash, landmarks, folder_id, cancel)) continue;
            groups_dirty = true;
            result.successful += 1;
            if (max_files != 0) remaining -= 1;
        }
    }
    // Bounded background calls leave dirty groups hidden until all catalog
    // queues drain or the bounded maintenance interval is reached.
    if (max_files == 0) {
        if (groups_dirty or try db.fingerprints.acousticGroupsDirty(algorithm_id)) {
            try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
            publications_since_rebuild.store(0, .release);
        }
    } else try rebuildGroupsIfDrained(allocator, algorithm_id);
    return result;
}

/// Publishes a file's landmarks with its verified duplicate edges. Returns
/// false when the file changed or vanished, leaving it pending.
pub fn publishLandmarks(allocator: std.mem.Allocator, algorithm_id: i64, file_id: i32, source_content_hash: i64, landmarks: []const fingerprint.Landmark, folder_id: ?i32, cancel: cancellation.Token) !bool {
    const blob = try fingerprint.serialize(allocator, landmarks);
    defer allocator.free(blob);
    const selected = try fingerprint.selectors(allocator, landmarks);
    defer allocator.free(selected);
    const scored = try scoreLandmarks(allocator, algorithm_id, landmarks, selected, folder_id, EDGE_CANDIDATE_LIMIT);
    defer allocator.free(scored);
    var edges: std.ArrayList(db.fingerprints.AcousticEdge) = .empty;
    defer edges.deinit(allocator);
    for (scored) |item| {
        if (item.id == file_id or item.match.aligned < 6 or item.match.score_ppm < 120_000) continue;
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

fn scoreLandmarks(
    allocator: std.mem.Allocator,
    algorithm_id: i64,
    landmarks: []const fingerprint.Landmark,
    selected: []const u32,
    folder_id: ?i32,
    candidate_limit: usize,
) ![]ScoredLandmark {
    const ids = try db.fingerprints.fingerprintCandidateIds(allocator, algorithm_id, selected, folder_id, candidate_limit);
    defer allocator.free(ids);

    var scratch = try fingerprint.CompareScratch.init(allocator, landmarks);
    defer scratch.deinit();
    var scored: std.ArrayList(ScoredLandmark) = .empty;
    errdefer scored.deinit(allocator);
    var offset: usize = 0;
    while (offset < ids.len) {
        const end = @min(ids.len, offset + 8);
        const batch = try db.fingerprints.loadFingerprintBatch(allocator, algorithm_id, ids[offset..end]);
        defer {
            for (batch) |stored| allocator.free(stored.landmarks);
            allocator.free(batch);
        }
        offset = end;
        for (batch) |stored| {
            try query_cancel.check();
            const reference = try fingerprint.deserialize(allocator, stored.landmarks);
            defer allocator.free(reference);
            const match = try scratch.compare(reference);
            if (match.aligned >= 3 and match.score_ppm >= 30_000) try scored.append(allocator, .{ .id = stored.file_id, .source_hash = stored.source_content_hash, .match = match });
        }
    }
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
    const scored = try scoreLandmarks(allocator, algorithm_id, landmarks, selected, folder_id, candidate_limit);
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
                        .candidate = candidate,
                        .embedding_rank = semantic_rank.rank,
                        .fused_score = ranking.semanticConfidence(semantic_rank.score),
                    });
                }
            }
        }
    }

    try query_cancel.check();
    // Sort lightweight 8-byte indices instead of swapping 3.4 KB SearchResult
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
    return switch (err) {
        error.FileTooLarge,
        error.TruncatedWav,
        error.NotWav,
        error.MalformedRiff,
        error.MalformedChunk,
        error.ChunkTooLarge,
        error.TruncatedChunk,
        error.DuplicateFormatChunk,
        error.MultipleDataChunks,
        error.MissingFormatChunk,
        error.MissingDataChunk,
        error.EmptyAudio,
        error.PartialAudioFrame,
        error.AudioTooLarge,
        error.MalformedFormat,
        error.UnsupportedChannelCount,
        error.UnsupportedSampleRate,
        error.MalformedExtensibleFormat,
        error.UnsupportedEncoding,
        error.UnsupportedBitDepth,
        error.UnsupportedValidBits,
        error.NonFiniteSample,
        error.InvalidFrameRange,
        error.ResamplerFailure,
        error.AudioTooShortForFingerprint,
        error.InsufficientFingerprintDetail,
        error.FingerprintTooLarge,
        error.FingerprintDurationLimit,
        error.TruncatedAudio,
        error.TruncatedAiff,
        error.MalformedAiff,
        => true,
        else => false,
    };
}
