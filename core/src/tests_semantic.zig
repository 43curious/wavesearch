//! Semantic tests, split from tests.zig.
const std = @import("std");
const db = @import("db.zig");
const audio = @import("audio.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const vector = @import("vector.zig");
const semantic = @import("semantic.zig");
const clap_provider = @import("clap_provider.zig");
const abi_c = @import("c");
const env_c = @import("c");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const Fixture = support.Fixture;
const writeFingerprintWav = support.writeFingerprintWav;
const writeFingerprintAiff = support.writeFingerprintAiff;
const resultName = support.resultName;
const openFixture = support.openFixture;
const rawScalar = support.rawScalar;
const rawExec = support.rawExec;

fn writeSineWav48k(dir: std.Io.Dir, relative_path: []const u8) !void {
    const rate: u32 = 48_000;
    const frames: u32 = rate;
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
        const sample: i16 = @intFromFloat(12000.0 * @sin(2.0 * std.math.pi * 440.0 * @as(f64, @floatFromInt(i)) / rate));
        std.mem.writeInt(i16, bytes[44 + i * 2 ..][0..2], sample, .little);
    }
    try dir.writeFile(io, .{ .sub_path = relative_path, .data = bytes });
}

test "exact 512-D scan fits a dispatch-sized worker stack" {
    const dimension = 512;
    const count = 1000;
    const vectors = try allocator.alloc(f32, count * dimension);
    defer allocator.free(vectors);
    @memset(vectors, 0);
    const ids = try allocator.alloc(i32, count);
    defer allocator.free(ids);
    const folders = try allocator.alloc(i32, count);
    defer allocator.free(folders);
    const durations = try allocator.alloc(i32, count);
    defer allocator.free(durations);
    for (0..count) |row| {
        vectors[row * dimension + (row % dimension)] = 1;
        ids[row] = @intCast(row + 1);
        folders[row] = 1;
        durations[row] = 100;
    }
    const query = try allocator.alloc(f32, dimension);
    defer allocator.free(query);
    @memset(query, 0);
    query[0] = 1;

    var failed: std.atomic.Value(bool) = .init(false);
    var worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, smallStackVectorWorker, .{ &failed, query, ids, folders, durations, vectors });
    worker.join();
    try std.testing.expect(!failed.load(.acquire));
}

fn smallStackVectorWorker(failed: *std.atomic.Value(bool), query: []const f32, ids: []const i32, folders: []const i32, durations: []const i32, vectors: []const f32) void {
    const matches = vector.exactTopK(std.heap.c_allocator, query, ids, folders, durations, vectors, query.len, .{}, 20) catch {
        failed.store(true, .release);
        return;
    };
    defer std.heap.c_allocator.free(matches);
    if (matches.len != 20 or matches[0].file_id != 1) failed.store(true, .release);
}

test "semantic embeddings preserve relocation invalidate changes and cascade deletes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const initial = [_]db.ScannedFile{.{
        .path = "/old/Stable.wav",
        .relative_path = "Stable.wav",
        .name = "Stable.wav",
        .search_text = "stable wav",
        .duration_ms = 100,
        .content_hash = 11,
        .file_size = 10,
        .mtime_ns = 20,
    }};
    try db.applyFolderIndex(1, &initial);
    const file_id: i32 = @intCast((try db.inspectFile("Stable.wav")).?.id);
    const model_id = try db.embeddings.setSemanticModel("clap/test@1", 3);
    try db.embeddings.upsertSemanticEmbedding(allocator, file_id, 11, &.{ 1, 0, 0 });
    const embedded = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), embedded.embedded_count);
    try std.testing.expectEqual(@as(i64, 0), embedded.pending_count);

    const relocated = [_]db.ScannedFile{.{
        .path = "/new-root/Stable.wav",
        .relative_path = "Stable.wav",
        .name = "ignored.wav",
        .search_text = "ignored",
        .duration_ms = 999,
        .content_hash = 11,
        .file_size = 10,
        .mtime_ns = 20,
    }};
    try db.applyFolderIndex(1, &relocated);
    const after_relocation = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), after_relocation.embedded_count);
    try std.testing.expectEqual(embedded.generation, after_relocation.generation);

    const changed = [_]db.ScannedFile{.{
        .path = "/new-root/Stable.wav",
        .relative_path = "Stable.wav",
        .name = "Stable.wav",
        .search_text = "stable changed",
        .duration_ms = 200,
        .content_hash = 22,
        .file_size = 11,
        .mtime_ns = 21,
    }};
    try db.applyFolderIndex(1, &changed);
    const invalidated = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 0), invalidated.embedded_count);
    try std.testing.expectEqual(@as(i64, 1), invalidated.pending_count);
    try std.testing.expect(invalidated.generation > after_relocation.generation);
    try std.testing.expectError(error.StaleContentHash, db.embeddings.upsertSemanticEmbedding(allocator, file_id, 11, &.{ 1, 0, 0 }));

    try db.embeddings.upsertSemanticEmbedding(allocator, file_id, 22, &.{ 1, 0, 0 });
    try db.applyFolderIndex(1, &.{});
    db.close();
    try std.testing.expectEqual(@as(i64, 0), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM file_embeddings;"));

    // Model-side cascading is part of the same schema contract.
    try openFixture(&fixture);
    const replacement = [_]db.ScannedFile{.{
        .path = "/x.wav",
        .relative_path = "x.wav",
        .name = "x.wav",
        .search_text = "x wav",
        .duration_ms = 1,
        .content_hash = 30,
        .file_size = 1,
        .mtime_ns = 1,
    }};
    try db.applyFolderIndex(2, &replacement);
    const replacement_id: i32 = @intCast((try db.inspectFile("x.wav")).?.id);
    _ = try db.embeddings.setSemanticModel("clap/test@1", 3);
    try db.embeddings.upsertSemanticEmbedding(allocator, replacement_id, 30, &.{ 1, 0, 0 });
    db.close();
    const delete_sql = try std.fmt.allocPrintSentinel(allocator, "PRAGMA foreign_keys=ON;DELETE FROM embedding_models WHERE id={d};", .{model_id}, 0);
    defer allocator.free(delete_sql);
    try rawExec(fixture.db_path, delete_sql);
    try std.testing.expectEqual(@as(i64, 0), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM file_embeddings;"));
}

test "semantic failures resume invalidate and remain isolated by model revision" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "a wav", .duration_ms = 10, .content_hash = 11, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/b.mp3", .relative_path = "b.mp3", .name = "b.mp3", .search_text = "b mp3", .duration_ms = 20, .content_hash = 22, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(3, &files);
    const a_id: i32 = @intCast((try db.inspectFile("a.wav")).?.id);
    const b_id: i32 = @intCast((try db.inspectFile("b.mp3")).?.id);
    const revision_one = try db.embeddings.setSemanticModel("clap/revision-one", 2);
    var pending = try db.embeddings.pendingSemanticFiles(allocator, null, 10);
    try std.testing.expectEqual(@as(usize, 2), pending.len);
    try std.testing.expect(pending[0].id < pending[1].id);
    db.embeddings.freePendingSemanticFiles(allocator, pending);

    try db.embeddings.recordEmbeddingFailure(a_id, 11, "decode", "bad wav");
    pending = try db.embeddings.pendingSemanticFiles(allocator, null, 10);
    defer db.embeddings.freePendingSemanticFiles(allocator, pending);
    try std.testing.expectEqual(@as(usize, 1), pending.len);
    try std.testing.expectEqual(b_id, pending[0].id);
    const after_a = try db.embeddings.pendingSemanticFilesForModelAfter(allocator, revision_one, null, 10, a_id, .all);
    defer db.embeddings.freePendingSemanticFiles(allocator, after_a);
    try std.testing.expectEqual(@as(usize, 1), after_a.len);
    try std.testing.expectEqual(b_id, after_a[0].id);
    const after_b = try db.embeddings.pendingSemanticFilesForModelAfter(allocator, revision_one, null, 10, b_id, .all);
    defer db.embeddings.freePendingSemanticFiles(allocator, after_b);
    try std.testing.expectEqual(@as(usize, 0), after_b.len);
    var status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), status.failed_count);
    try std.testing.expectEqual(@as(i64, 1), status.pending_count);

    _ = try db.embeddings.setSemanticModel("clap/revision-two", 2);
    status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 0), status.failed_count);
    try std.testing.expectEqual(@as(i64, 2), status.pending_count);
    try db.embeddings.recordEmbeddingFailureForModel(revision_one, b_id, 22, "unsupported", "only wav");
    _ = try db.embeddings.setSemanticModel("clap/revision-one", 2);
    status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 2), status.failed_count);
    try std.testing.expectEqual(@as(i64, 0), status.pending_count);

    // A successful matching upsert clears a prior failure atomically.
    try db.embeddings.upsertSemanticEmbedding(allocator, a_id, 11, &.{ 1, 0 });
    status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), status.failed_count);
    try std.testing.expectEqual(@as(i64, 1), status.embedded_count);

    const changed = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "changed", .duration_ms = 10, .content_hash = 33, .file_size = 2, .mtime_ns = 2 },
        files[1],
    };
    try db.applyFolderIndex(3, &changed);
    try std.testing.expectError(error.StaleContentHash, db.embeddings.recordEmbeddingFailure(a_id, 11, "decode", "stale"));
    status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 0), status.embedded_count);
    try std.testing.expectEqual(@as(i64, 1), status.failed_count); // b remains failed
    try std.testing.expectEqual(@as(i64, 1), status.pending_count); // changed a resumes
}

test "model activation counts compact snapshots and normalized upserts" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "a wav", .duration_ms = 100, .content_hash = 1, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/b.wav", .relative_path = "b.wav", .name = "b.wav", .search_text = "b wav", .duration_ms = 200, .content_hash = 2, .file_size = 2, .mtime_ns = 2 },
    };
    try db.applyFolderIndex(4, &files);
    const a_id: i32 = @intCast((try db.inspectFile("a.wav")).?.id);
    const first_model = try db.embeddings.registerSemanticModel("provider/model@sha256:one", 2);
    try db.embeddings.activateSemanticModel(first_model);
    try std.testing.expectError(error.VectorNotNormalized, db.embeddings.upsertSemanticEmbedding(allocator, a_id, 1, &.{ 2, 0 }));
    try std.testing.expectError(error.NonFiniteVector, db.embeddings.upsertSemanticEmbedding(allocator, a_id, 1, &.{ std.math.inf(f32), 0 }));
    try db.embeddings.upsertSemanticEmbedding(allocator, a_id, 1, &.{ 1, 0 });
    var status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), status.embedded_count);
    try std.testing.expectEqual(@as(i64, 1), status.pending_count);
    var snapshot = (try db.embeddings.loadActiveVectorSnapshot(allocator)).?;
    defer snapshot.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), snapshot.file_ids.len);
    try std.testing.expectEqual(@as(usize, 2), snapshot.dimension);
    try std.testing.expectEqualSlices(f32, &.{ 1, 0 }, snapshot.vectors);
    try std.testing.expect(!@hasField(db.Candidate, "vector"));

    _ = try db.embeddings.setSemanticModel("provider/model@sha256:two", 2);
    status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 0), status.embedded_count);
    try std.testing.expectEqual(@as(i64, 2), status.pending_count);
    _ = try db.embeddings.setSemanticModel("provider/model@sha256:one", 2);
    status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), status.embedded_count);
    try std.testing.expectError(error.ModelIdentityConflict, db.embeddings.setSemanticModel("provider/model@sha256:one", 3));
}

test "sequential lexical and hybrid stages reuse candidates and invalidate on catalog changes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.insertSyntheticBenchmarkFiles(100);
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    _ = try db.embeddings.setSemanticModel("test/request-reuse", 2);
    var results: [100]main_c.WSResult = undefined;
    try std.testing.expect(main_c.ws_search_v2(request, "impact", -1, &results, results.len, 1) > 0);
    try std.testing.expect(main_c.ws_search_v2(request, "impact", -1, &results, results.len, 0) > 0);
    const previous_request = @import("query.zig").current;
    @import("query.zig").current = request;
    defer @import("query.zig").current = previous_request;
    try std.testing.expect(try search.searchWithEmbedding(allocator, "impact", &.{ 1, 0 }, null, &results, results.len) > 0);
    try std.testing.expectEqual(@as(usize, 1), request.lexical_builds);
    try std.testing.expect(request.lexical.?.limit >= 256);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_search_needs_refinement("<2s"));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_search_needs_refinement("impact"));
    try db.removeFolder(0);
    try std.testing.expect(main_c.ws_search_v2(request, "impact", -1, &results, results.len, 0) > 0);
    try std.testing.expectEqual(@as(usize, 2), request.lexical_builds);
    try std.testing.expect(main_c.ws_search_v2(request, "rain", -1, &results, results.len, 0) > 0);
    try std.testing.expectEqual(@as(usize, 3), request.lexical_builds);
    main_c.ws_query_cancel(request);
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_search_v2(request, "impact", -1, &results, results.len, 0));
}

test "semantic retrieval hybrid fusion filters and lexical-only fallback are deterministic" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/Rain.wav", .relative_path = "Rain.wav", .name = "Rain.wav", .search_text = "rain wav", .duration_ms = 100, .content_hash = 101, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/Ocean.wav", .relative_path = "Ocean.wav", .name = "Ocean.wav", .search_text = "ocean wav", .duration_ms = 500, .content_hash = 102, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/Metal.wav", .relative_path = "Metal.wav", .name = "Metal.wav", .search_text = "metal wav", .duration_ms = 100, .content_hash = 103, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, files[0..1]);
    try db.applyFolderIndex(2, files[1..]);
    _ = try db.embeddings.setSemanticModel("test/hybrid@1", 2);
    const rain: i32 = @intCast((try db.inspectFile("Rain.wav")).?.id);
    const ocean: i32 = @intCast((try db.inspectFile("Ocean.wav")).?.id);
    const metal: i32 = @intCast((try db.inspectFile("Metal.wav")).?.id);
    try db.embeddings.upsertSemanticEmbedding(allocator, rain, 101, &.{ 0, 1 });
    try db.embeddings.upsertSemanticEmbedding(allocator, ocean, 102, &.{ 1, 0 });
    try db.embeddings.upsertSemanticEmbedding(allocator, metal, 103, &.{ -1, 0 });

    // The bounded reader is reusable after a completed scan; this catches
    // stale interrupted-transaction state without requiring a second connection.
    const streamed = (try db.embeddings.streamActiveVectorTopK(allocator, &.{ 1, 0 }, .{}, 3)).?;
    defer allocator.free(streamed.matches);
    try std.testing.expectEqual(@as(usize, 3), streamed.matches.len);
    const streamed_again = (try db.embeddings.streamActiveVectorTopK(allocator, &.{ 1, 0 }, .{}, 3)).?;
    defer allocator.free(streamed_again.matches);
    try std.testing.expectEqualSlices(vector.Match, streamed.matches, streamed_again.matches);
    try std.testing.expectEqual(@as(i64, 102), streamed.matches[0].source_content_hash);
    // Background embedding generations do not invalidate unchanged scored files.
    try db.embeddings.upsertSemanticEmbedding(allocator, metal, 103, &.{ -1, 0 });
    const hydrated = try db.embeddings.candidatesForSemanticIds(allocator, &.{ rain, ocean, metal }, streamed.model_id, streamed.connection_serial);
    defer allocator.free(hydrated);
    try std.testing.expectEqual(@as(usize, 3), hydrated.len);

    var results: [8]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "water", null, &results, results.len));
    var count = try search.searchWithEmbedding(allocator, "water", &.{ 1, 0 }, null, &results, results.len);
    // Unrelated zero-confidence semantic-only rows are not result fillers.
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("Ocean.wav", resultName(&results[0]));

    // A catalog write between lexical and semantic reads retries with the same
    // embedding; only persistent churn reports a stale snapshot.
    search.test_after_hybrid_retrieval = bumpCatalogGeneration;
    defer search.test_after_hybrid_retrieval = null;
    stale_writes_left = 2;
    count = try search.searchWithEmbedding(allocator, "water", &.{ 1, 0 }, null, &results, results.len);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("Ocean.wav", resultName(&results[0]));
    try std.testing.expectEqual(@as(usize, 0), stale_writes_left);
    stale_writes_left = 3;
    try std.testing.expectError(error.StaleSemanticSnapshot, search.searchWithEmbedding(allocator, "water", &.{ 1, 0 }, null, &results, results.len));
    search.test_after_hybrid_retrieval = null;

    count = try search.searchWithEmbedding(allocator, "rain", &.{ 1, 0 }, null, &results, results.len);
    try std.testing.expect(count >= 2);
    try std.testing.expectEqualStrings("Rain.wav", resultName(&results[0]));

    count = try search.searchWithEmbedding(allocator, "water <200ms", &.{ 1, 0 }, 1, &results, results.len);
    try std.testing.expectEqual(@as(usize, 0), count);
    try std.testing.expectError(error.DimensionMismatch, search.searchWithEmbedding(allocator, "water", &.{ 1, 0, 0 }, null, &results, results.len));
}

test "additive semantic C ABI layout pointer validation and behavior" {
    try std.testing.expectEqual(@sizeOf(abi_c.WSSemanticStatus), @sizeOf(main_c.WSSemanticStatus));
    try std.testing.expectEqual(@alignOf(abi_c.WSSemanticStatus), @alignOf(main_c.WSSemanticStatus));
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(main_c.WSSemanticStatus, "struct_size"));
    try std.testing.expectEqual(@as(usize, 16), @offsetOf(main_c.WSSemanticStatus, "model_id"));
    try std.testing.expectEqual(@as(usize, 48), @offsetOf(main_c.WSSemanticStatus, "model_key"));
    try std.testing.expectEqual(@as(usize, 176), @offsetOf(main_c.WSSemanticStatus, "failed_count"));
    try std.testing.expectEqual(@as(usize, 184), @offsetOf(main_c.WSSemanticStatus, "provider_loaded"));
    try std.testing.expectEqual(@as(usize, 192), @sizeOf(main_c.WSSemanticStatus));
    try std.testing.expectEqual(@sizeOf(abi_c.WSAcousticStatus), @sizeOf(main_c.WSAcousticStatus));
    try std.testing.expectEqual(@sizeOf(abi_c.WSExampleResult), @sizeOf(main_c.WSExampleResult));
    try std.testing.expectEqual(@sizeOf(abi_c.WSAcousticGroup), @sizeOf(main_c.WSAcousticGroup));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(main_c.WSAcousticStatus));
    try std.testing.expectEqual(@as(usize, 1344), @sizeOf(main_c.WSExampleResult));
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(main_c.WSAcousticGroup));
    try std.testing.expectEqual(@sizeOf(abi_c.WSOperationStatus), @sizeOf(main_c.WSOperationStatus));
    try std.testing.expectEqual(@sizeOf(abi_c.WSIntegrityReport), @sizeOf(main_c.WSIntegrityReport));
    try std.testing.expectEqual(@as(usize, 56), @sizeOf(main_c.WSOperationStatus));
    try std.testing.expectEqual(@as(usize, 24), @sizeOf(main_c.WSIntegrityReport));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_clap_load(null, null, 0));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_clap_index_pending_v2(-2, -1, main_c.ws_refinement_generation()));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_semantic_model_set(null, 2));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_semantic_status(null));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_search_with_embedding(null, null, 0, -2, null, -1));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_acoustic_index_pending_v2(-2, 0, main_c.ws_refinement_generation()));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_acoustic_status(null));
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_search_by_example_v2(request, null, -1, null, 1));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_search_by_example_pcm_v2(request, null, 1, 1, 48_000, -1, null, 1));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_acoustic_group(0, null));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_operation_status(null));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_integrity_check(0, null));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_backup_create(null));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_backup_restore(null));

    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{
        .path = "/Semantic.wav",
        .relative_path = "Semantic.wav",
        .name = "Semantic.wav",
        .search_text = "semantic wav",
        .duration_ms = 100,
        .content_hash = 77,
        .file_size = 1,
        .mtime_ns = 1,
    }};
    try db.applyFolderIndex(1, &files);
    const id: i32 = @intCast((try db.inspectFile("Semantic.wav")).?.id);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_semantic_model_set("abi/model@1", 2));
    const values = [_]f32{ 1, 0 };
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_semantic_embedding_upsert(id, 77, &values, values.len));
    var status = std.mem.zeroes(main_c.WSSemanticStatus);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_semantic_status(&status));
    status.struct_size = @sizeOf(main_c.WSSemanticStatus);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_semantic_status(&status));
    try std.testing.expectEqual(@as(u32, @sizeOf(main_c.WSSemanticStatus)), status.struct_size);
    try std.testing.expectEqual(@as(u32, 2), status.version);
    try std.testing.expectEqual(@as(c_int, 1), status.active);
    try std.testing.expectEqual(@as(i64, 1), status.embedded_count);

    // The unified snapshot, read under one catalog lock, matches the per-queue exports.
    var unified = std.mem.zeroes(abi_c.WSRefinementStatus);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_refinement_status_v1(&unified));
    unified.struct_size = @sizeOf(abi_c.WSRefinementStatus);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_refinement_status_v1(&unified));
    var acoustic_status = std.mem.zeroes(main_c.WSAcousticStatus);
    acoustic_status.struct_size = @sizeOf(main_c.WSAcousticStatus);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_acoustic_status(&acoustic_status));
    var waveform_status = std.mem.zeroes(main_c.WSWaveformCacheStatus);
    waveform_status.struct_size = @sizeOf(main_c.WSWaveformCacheStatus);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_cache_status(&waveform_status));
    try std.testing.expectEqual(@as(u32, abi_c.WS_REFINEMENT_STATUS_VERSION), unified.version);
    try std.testing.expectEqual(@as(i64, 1), unified.semantic_ready);
    try std.testing.expectEqual(status.pending_count, unified.semantic_pending);
    try std.testing.expectEqual(status.failed_count, unified.semantic_failed);
    try std.testing.expectEqual(@as(i64, 1), unified.acoustic_pending);
    try std.testing.expectEqual(acoustic_status.indexed_count, unified.acoustic_ready);
    try std.testing.expectEqual(acoustic_status.failed_count, unified.acoustic_failed);
    try std.testing.expectEqual(@as(i64, 1), unified.waveform_pending);
    try std.testing.expectEqual(waveform_status.universal_count, unified.waveform_ready);
    try std.testing.expectEqual(waveform_status.failed_count, unified.waveform_failed);
    try std.testing.expectEqual(@as(u32, @intCast(main_c.ws_waveform_work_pending())), unified.waveform_work_pending);
    try std.testing.expectEqual(@as(u32, 0), unified.semantic_available);

    var out: [2]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_search_with_embedding("concept", &values, values.len, -1, &out, out.len));
    try std.testing.expectEqualStrings("Semantic.wav", resultName(&out[0]));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_semantic_embedding_upsert(id, 77, null, 2));
}

test "opt-in real CLAP provider text and generated 48k WAV integration" {
    const runtime_ptr = env_c.getenv("WS_ORT_LIBRARY") orelse return error.SkipZigTest;
    const model_ptr = env_c.getenv("WS_CLAP_MODEL_DIR") orelse return error.SkipZigTest;
    const runtime = std.mem.span(runtime_ptr);
    const model_dir = std.mem.span(model_ptr);

    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try fixture.tmp.dir.createDir(io, "sounds", .default_dir);
    try writeSineWav48k(fixture.tmp.dir, "sounds/sine.wav");
    try writeFingerprintWav(fixture.tmp.dir, "sounds/long.wav", 48_000, 0, 15.0, 0.7, false);
    try writeFingerprintAiff(fixture.tmp.dir, "sounds/equivalent.aiff", 48_000, 1.0, 0.7);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/not-supported.mp3", .data = "not an audio decoder fixture" });
    const wav_path = try fixture.path("sounds/sine.wav");
    defer allocator.free(wav_path);

    try clap_provider.load(runtime, model_dir, 1);
    defer clap_provider.unload();
    var loaded_status = std.mem.zeroes(main_c.WSSemanticStatus);
    loaded_status.struct_size = @sizeOf(main_c.WSSemanticStatus);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_semantic_status(&loaded_status));
    try std.testing.expectEqual(@as(c_int, 1), loaded_status.provider_loaded);
    var provider_ref = clap_provider.acquire().?;
    var ids: [77]i64 = undefined;
    var mask: [77]i64 = undefined;
    try provider_ref.provider.tokenize("dog", &ids, &mask);
    try std.testing.expectEqualSlices(i64, &.{ 0, 16319, 2 }, ids[0..3]);
    try provider_ref.provider.tokenize("ocean waves", &ids, &mask);
    try std.testing.expectEqualSlices(i64, &.{ 0, 139, 35210, 6995, 2 }, ids[0..5]);
    try std.testing.expect(!provider_ref.provider.sessions.audioLoaded());

    var dog: [512]f32 = undefined;
    var rain: [512]f32 = undefined;
    var audio_embedding: [512]f32 = undefined;
    try clap_provider.embedText("dog", &dog);
    try clap_provider.embedText("rain", &rain);
    // Text search alone never opens the audio encoder.
    try std.testing.expect(!provider_ref.provider.sessions.audioLoaded());
    try clap_provider.embedAudio(wav_path, &audio_embedding);
    try std.testing.expect(provider_ref.provider.sessions.audioLoaded());
    provider_ref.release();
    const sounds_path = try fixture.path("sounds");
    defer allocator.free(sounds_path);
    try search.indexFolder(allocator, 12, sounds_path);
    // Drain with one-file bounded steps so the final file (without an extra
    // empty call) triggers audio-session release while mid-run steps do not.
    var indexed = clap_provider.IndexResult{};
    for (0..4) |step| {
        const one = try clap_provider.indexPending(allocator, 12, 1);
        indexed.attempted += one.attempted;
        indexed.successful += one.successful;
        indexed.failed += one.failed;
        var mid_ref = clap_provider.acquire().?;
        defer mid_ref.release();
        if (step < 3) try std.testing.expect(mid_ref.provider.sessions.audioLoaded());
    }
    try std.testing.expectEqual(@as(usize, 4), indexed.attempted);
    try std.testing.expectEqual(@as(usize, 3), indexed.successful);
    try std.testing.expectEqual(@as(usize, 1), indexed.failed);
    const semantic_status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 3), semantic_status.embedded_count);
    try std.testing.expectEqual(@as(i64, 1), semantic_status.failed_count);
    try std.testing.expectEqual(@as(i64, 0), semantic_status.pending_count);
    // A drained queue releases the audio encoder; text search keeps working.
    var drained_ref = clap_provider.acquire().?;
    try std.testing.expect(!drained_ref.provider.sessions.audioLoaded());
    drained_ref.release();
    try clap_provider.embedText("thunder", &rain);
    try clap_provider.embedText("rain", &rain);
    for ([_][]const f32{ &dog, &rain, &audio_embedding }) |values| {
        var norm: f64 = 0;
        for (values) |value| {
            try std.testing.expect(std.math.isFinite(value));
            norm += @as(f64, value) * value;
        }
        try std.testing.expectApproxEqAbs(@as(f64, 1), norm, 2.0e-4);
    }
    const text_cosine = try vector.dot(&dog, &rain);
    const dog_audio = try vector.dot(&dog, &audio_embedding);
    const rain_audio = try vector.dot(&rain, &audio_embedding);
    try std.testing.expect(text_cosine < 0.999 and text_cosine > -1.001);
    try std.testing.expect(@abs(dog_audio - rain_audio) > 1.0e-5);
}

test "opt-in host-decoded PCM produces the core's semantic embedding with a real CLAP model" {
    const runtime_ptr = env_c.getenv("WS_ORT_LIBRARY") orelse return error.SkipZigTest;
    const model_ptr = env_c.getenv("WS_CLAP_MODEL_DIR") orelse return error.SkipZigTest;
    const host_audio = @import("host_audio.zig");
    var fixture = try Fixture.init();
    defer fixture.deinit();
    defer host_audio.setEnabled(false) catch {};
    try fixture.tmp.dir.createDir(io, "host", .default_dir);
    // 12 s spans two CLAP windows. The stand-in compressed file holds the same
    // samples without a header, so only the host can decode it.
    try writeFingerprintWav(fixture.tmp.dir, "host/source.wav", 48_000, 0, 12.0, 0.7, false);
    const wav = try fixture.tmp.dir.readFileAlloc(io, "host/source.wav", allocator, .limited(4 << 20));
    defer allocator.free(wav);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "host/copy.flac", .data = wav[44..] });
    try openFixture(&fixture);
    const folder = try fixture.path("host");
    defer allocator.free(folder);
    try search.indexFolder(allocator, 1, folder);
    const source_id: i32 = @intCast((try db.inspectFile("source.wav")).?.id);
    const copy_id: i32 = @intCast((try db.inspectFile("copy.flac")).?.id);

    try clap_provider.load(std.mem.span(runtime_ptr), std.mem.span(model_ptr), 2);
    defer clap_provider.unload();
    try host_audio.setEnabled(true);
    const core = try clap_provider.indexPending(allocator, 1, 1);
    try std.testing.expectEqual(@as(usize, 1), core.successful);
    try std.testing.expectEqual(@as(usize, 0), core.failed);
    // Host-decoded copy.flac is still pending, so the audio session stays warm.
    {
        var warm_ref = clap_provider.acquire().?;
        defer warm_ref.release();
        try std.testing.expect(warm_ref.provider.sessions.audioLoaded());
    }

    var item = (try host_audio.next(allocator, 1, 0)).?;
    defer item.deinit(allocator);
    try std.testing.expectEqual(copy_id, item.file_id);
    try std.testing.expect(item.needs.semantic);
    const frames = (wav.len - 44) / 2;
    const pcm = try allocator.alloc(f32, frames);
    defer allocator.free(pcm);
    for (pcm, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(std.mem.readInt(i16, wav[44 + i * 2 ..][0..2], .little))) / 32768.0;
    const session = try host_audio.Session.create(allocator, copy_id, item.content_hash, item.needs, frames, 1, 48_000);
    defer session.destroy();
    var offset: usize = 0;
    while (offset < frames) : (offset += 32_768) try session.push(pcm[offset..@min(frames, offset + 32_768)]);
    const published = try session.finish(@import("cancellation.zig").currentGeneration());
    try std.testing.expect(published.semantic);
    // Final host-decoded publication drained global pending work and released the audio session.
    {
        var drained_ref = clap_provider.acquire().?;
        defer drained_ref.release();
        try std.testing.expect(!drained_ref.provider.sessions.audioLoaded());
    }

    var snapshot = (try db.embeddings.loadActiveVectorSnapshot(allocator)).?;
    defer snapshot.deinit(allocator);
    var vectors: [2]?[]const f32 = .{ null, null };
    for (snapshot.file_ids, 0..) |id, row| {
        const values = snapshot.vectors[row * snapshot.dimension ..][0..snapshot.dimension];
        if (id == source_id) vectors[0] = values;
        if (id == copy_id) vectors[1] = values;
    }
    try std.testing.expectEqualSlices(f32, vectors[0].?, vectors[1].?);
}

var stale_writes_left: usize = 0;

fn bumpCatalogGeneration() void {
    if (stale_writes_left == 0) return;
    stale_writes_left -= 1;
    db.lock();
    defer db.mutex.unlock();
    db.execLocked("UPDATE catalog_stats SET generation=generation+1 WHERE singleton=1") catch @panic("generation bump failed");
}
