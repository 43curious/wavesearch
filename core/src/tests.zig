const std = @import("std");
const db = @import("db.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const tokenizer = @import("tokenizer.zig");
const clap_audio = @import("clap_audio.zig");
const onnx_runtime = @import("onnx_runtime.zig");
const model_manifest = @import("model_manifest.zig");
const clap_provider = @import("clap_provider.zig");
const sync = @import("sync.zig");
const fingerprint = @import("fingerprint.zig");
const acoustic = @import("acoustic.zig");
const waveform = @import("waveform.zig");
const operations = @import("operations.zig");
const c = db.c;
const abi_c = @import("c");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const repeatedString = support.repeatedString;
const Fixture = support.Fixture;
const writeWav = support.writeWav;
const resultName = support.resultName;
const openFixture = support.openFixture;
const rawScalar = support.rawScalar;
const rawExec = support.rawExec;

test "module tests are included" {
    std.testing.refAllDecls(tokenizer);
    std.testing.refAllDecls(@import("spectrum.zig"));
    std.testing.refAllDecls(@import("audio_formats.zig"));
    std.testing.refAllDecls(clap_audio);
    std.testing.refAllDecls(@import("wave64.zig"));
    std.testing.refAllDecls(@import("wav_chunks.zig"));
    std.testing.refAllDecls(onnx_runtime);
    std.testing.refAllDecls(model_manifest);
    std.testing.refAllDecls(clap_provider);
    std.testing.refAllDecls(sync);
    std.testing.refAllDecls(@import("refinement_schedule.zig"));
    std.testing.refAllDecls(@import("semantic_segments.zig"));
    std.testing.refAllDecls(@import("coverage_relevance.zig"));
    std.testing.refAllDecls(@import("audio_fuzz.zig"));
    std.testing.refAllDecls(@import("sound_vocabulary.zig"));
    std.testing.refAllDecls(@import("spanish_prompts.zig"));
    _ = @import("tests_selects.zig");
    _ = @import("tests_migrations.zig");
    _ = @import("tests_waveforms.zig");
    _ = @import("tests_semantic.zig");
    _ = @import("tests_acoustic.zig");
    _ = @import("tests_metadata.zig");
}

test "FTS query building quotes tokens and duration parsing is bounded" {
    const simple = search.buildQuery("BigBoom-file.wav");
    try std.testing.expectEqualStrings("\"big\"* AND \"boom\"* AND \"file\"* AND \"wav\"*", simple.slice());

    const escaped = search.buildQuery("stone \" OR *");
    try std.testing.expectEqualStrings("\"stone\"* AND \"or\"*", escaped.slice());
    try std.testing.expect(std.mem.indexOf(u8, escaped.slice(), "\" OR *") == null);
    const long = search.buildQuery(repeatedString("abcdefghij ", 200));
    try std.testing.expect(long.len <= search.MAX_QUERY_LEN);
    try std.testing.expect(long.slice()[long.len - 1] == '*');

    try std.testing.expectEqual(@as(?i32, 500), search.parseDurationMs("500ms"));
    try std.testing.expectEqual(@as(?i32, 1500), search.parseDurationMs("1.5s"));
    try std.testing.expectEqual(@as(?i32, 2000), search.parseDurationMs("2"));
    try std.testing.expectEqual(@as(?i32, null), search.parseDurationMs("nan"));
    try std.testing.expectEqual(@as(?i32, null), search.parseDurationMs("-2s"));
    const parsed = search.parseSearchQuery("whoosh >1s <2.5s");
    try std.testing.expectEqualStrings("whoosh", parsed.text.slice());
    try std.testing.expectEqual(@as(i32, 1001), parsed.min_ms);
    try std.testing.expectEqual(@as(i32, 2499), parsed.max_ms);
    try std.testing.expect(!parsed.impossible);
    try std.testing.expect(search.parseSearchQuery("<0ms").impossible);
    try std.testing.expect(search.parseSearchQuery(">2s <1s").impossible);
    try std.testing.expect(search.parseSearchQuery("<1ms").impossible);
    try std.testing.expect(search.parseSearchQuery(">2s =1s").impossible);
    try std.testing.expect(search.parseSearchQuery("=1s >2s").impossible);
    try std.testing.expect(search.parseSearchQuery("=1s =3s").impossible);
}

test "indexed substring typo duration and folder retrieval use FTS indexes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "one", .default_dir);
    try fixture.tmp.dir.createDir(io, "two", .default_dir);
    try writeWav(fixture.tmp.dir, "one/Impact.wav", 1000, 1);
    try writeWav(fixture.tmp.dir, "one/ExactBoundary.wav", 2000, 4);
    try writeWav(fixture.tmp.dir, "one/SubmarineDive.wav", 3000, 2);
    try writeWav(fixture.tmp.dir, "two/WhooshTransition.wav", 1500, 3);
    try openFixture(&fixture);
    const one = try fixture.path("one");
    defer allocator.free(one);
    const two = try fixture.path("two");
    defer allocator.free(two);
    try search.indexFolder(allocator, 1, one);
    try search.indexFolder(allocator, 2, two);

    var results: [16]main_c.WSResult = undefined;
    var count = try search.search(allocator, "marine", null, &results, results.len);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("SubmarineDive.wav", resultName(&results[0]));

    count = try search.search(allocator, "impaxt", null, &results, results.len);
    try std.testing.expect(count >= 1);
    try std.testing.expectEqualStrings("Impact.wav", resultName(&results[0]));

    count = try search.search(allocator, "<2s", null, &results, results.len);
    try std.testing.expectEqual(@as(usize, 2), count);
    count = try search.search(allocator, "<2s", 1, &results, results.len);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("Impact.wav", resultName(&results[0]));
    count = try search.search(allocator, ">1s", null, &results, results.len);
    try std.testing.expectEqual(@as(usize, 3), count);

    count = try search.search(allocator, "***", null, &results, results.len);
    try std.testing.expectEqual(@as(usize, 0), count);

    count = try search.search(allocator, "hit", null, &results, results.len);
    try std.testing.expect(count >= 1);
    try std.testing.expectEqualStrings("Impact.wav", resultName(&results[0]));

    const production = @embedFile("search.zig");
    try std.testing.expect(std.mem.indexOf(u8, production, " LIKE ") == null);
    try std.testing.expect(std.mem.indexOf(u8, production, "%query%") == null);
}

test "exact prefix and substring rank before typo candidates" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "sounds", .default_dir);
    try writeWav(fixture.tmp.dir, "sounds/Impact.wav", 500, 1);
    try writeWav(fixture.tmp.dir, "sounds/ImpactLong.wav", 500, 2);
    try writeWav(fixture.tmp.dir, "sounds/MyImpactTail.wav", 500, 3);
    try writeWav(fixture.tmp.dir, "sounds/Impaxt.wav", 500, 4);
    try openFixture(&fixture);
    const sounds = try fixture.path("sounds");
    defer allocator.free(sounds);
    try search.indexFolder(allocator, 1, sounds);
    var results: [16]main_c.WSResult = undefined;
    const count = try search.search(allocator, "impact", null, &results, results.len);
    try std.testing.expect(count >= 4);
    try std.testing.expectEqualStrings("Impact.wav", resultName(&results[0]));
    try std.testing.expectEqualStrings("ImpactLong.wav", resultName(&results[1]));
    try std.testing.expectEqualStrings("MyImpactTail.wav", resultName(&results[2]));
    try std.testing.expectEqualStrings("Impaxt.wav", resultName(&results[3]));
}

test "incremental reindex preserves unchanged ids hashes and waveforms and clears changed waveform" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "sounds", .default_dir);
    try writeWav(fixture.tmp.dir, "sounds/Stable.wav", 500, 11);
    try writeWav(fixture.tmp.dir, "sounds/Gone.wav", 250, 12);
    try openFixture(&fixture);
    const sounds = try fixture.path("sounds");
    defer allocator.free(sounds);
    try search.indexFolder(allocator, 3, sounds);
    const file_path = try fixture.path("sounds/Stable.wav");
    defer allocator.free(file_path);
    const samples = [_]f32{ 0.1, 0.2, 0.3 };
    try db.waveforms.saveWaveform(file_path, &samples);
    const before = (try db.inspectFile("Stable.wav")).?;

    try fixture.tmp.dir.deleteFile(io, "sounds/Gone.wav");
    try search.indexFolder(allocator, 3, sounds);
    const unchanged = (try db.inspectFile("Stable.wav")).?;
    var results: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "stable", 3, &results, results.len));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(3));
    try std.testing.expect((try db.inspectFile("Gone.wav")) == null);
    try std.testing.expectEqual(before.id, unchanged.id);
    try std.testing.expectEqual(before.content_hash, unchanged.content_hash);
    try std.testing.expect(unchanged.has_waveform);

    try writeWav(fixture.tmp.dir, "sounds/Stable.wav", 750, 22);
    try search.indexFolder(allocator, 3, sounds);
    const changed = (try db.inspectFile("Stable.wav")).?;
    try std.testing.expectEqual(before.id, changed.id);
    try std.testing.expect(changed.content_hash != before.content_hash);
    try std.testing.expect(!changed.has_waveform);
}

test "index update rolls back atomically on a duplicate scanned path" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const initial = [_]db.ScannedFile{.{
        .path = "/a.wav",
        .relative_path = "a.wav",
        .name = "a.wav",
        .search_text = "a wav",
        .duration_ms = 100,
        .content_hash = 10,
        .file_size = 100,
        .mtime_ns = 1,
    }};
    try db.applyFolderIndex(9, &initial);
    const broken = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "changed", .duration_ms = 200, .content_hash = 20, .file_size = 200, .mtime_ns = 2 },
        .{ .path = "/other.wav", .relative_path = "a.wav", .name = "other.wav", .search_text = "other", .duration_ms = 1, .content_hash = 1, .file_size = 1, .mtime_ns = 1 },
    };
    try std.testing.expectError(error.DuplicateRelativePath, db.applyFolderIndex(9, &broken));
    const after = (try db.inspectFile("a.wav")).?;
    try std.testing.expectEqual(@as(i64, 100), after.file_size);
    try std.testing.expectEqual(@as(i64, 10), after.content_hash);
}

test "ranked search fits a dispatch-sized worker stack" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    var owned_paths: std.ArrayList([]u8) = .empty;
    defer {
        for (owned_paths.items) |path| allocator.free(path);
        owned_paths.deinit(allocator);
    }
    var records: std.ArrayList(db.ScannedFile) = .empty;
    defer records.deinit(allocator);
    for (0..256) |i| {
        const path = try std.fmt.allocPrint(allocator, "/impact-{d}.wav", .{i});
        try owned_paths.append(allocator, path);
        const name = path[1..];
        try records.append(allocator, .{
            .path = path,
            .relative_path = name,
            .name = name,
            .search_text = name,
            .duration_ms = 100,
            .content_hash = @intCast(i + 1),
            .file_size = 100,
            .mtime_ns = 1,
        });
    }
    try db.applyFolderIndex(10, records.items);

    var failed: std.atomic.Value(bool) = .init(false);
    var worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, smallStackSearchWorker, .{&failed});
    worker.join();
    try std.testing.expect(!failed.load(.acquire));
}

fn smallStackSearchWorker(failed: *std.atomic.Value(bool)) void {
    const out = std.heap.c_allocator.alloc(main_c.WSResult, 500) catch {
        failed.store(true, .release);
        return;
    };
    defer std.heap.c_allocator.free(out);
    const count = search.search(std.heap.c_allocator, "impact", null, out.ptr, out.len) catch {
        failed.store(true, .release);
        return;
    };
    if (count != 256) failed.store(true, .release);
}

test "cancelled scans preserve live index and deep scans hash every file" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "cancel", .default_dir);
    try writeWav(fixture.tmp.dir, "cancel/one.wav", 100, 1);
    try openFixture(&fixture);
    const folder = try fixture.path("cancel");
    defer allocator.free(folder);
    try search.indexFolder(allocator, 9, folder);
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(9));
    try writeWav(fixture.tmp.dir, "cancel/two.wav", 100, 2);
    var cancelled = std.atomic.Value(bool).init(true);
    var discovered = std.atomic.Value(u64).init(0);
    try std.testing.expectError(error.Cancelled, search.indexFolderWithOptions(allocator, 9, folder, .{ .cancel = &cancelled, .discovered = &discovered }));
    try std.testing.expectError(error.Cancelled, search.indexFolderWithOptions(allocator, 9, folder, .{ .fast = true, .cancel = &cancelled, .discovered = &discovered }));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(9));
    cancelled.store(false, .release);
    try search.indexFolderWithOptions(allocator, 9, folder, .{ .deep = true, .cancel = &cancelled, .discovered = &discovered });
    try std.testing.expectEqual(@as(c_int, 2), try db.countForFolder(9));
    try std.testing.expect(discovered.load(.acquire) >= 2);
}

test "online backup restore and integrity checks recover the live database" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{ .path = "/backup.wav", .relative_path = "backup.wav", .name = "backup.wav", .search_text = "backup wav", .duration_ms = 1, .content_hash = 9, .file_size = 1, .mtime_ns = 1 }};
    try db.applyFolderIndex(4, &files);
    const before = try db.backup.integrityCheck(true);
    try std.testing.expectEqual(@as(u32, 0), before.errors_found);
    try std.testing.expectError(error.UnsafeBackupDestination, db.backup.backupTo(fixture.db_path));
    var original_claim = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    original_claim.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&original_claim));
    const backup_path = try fixture.path("backup.sqlite");
    defer allocator.free(backup_path);
    try db.backup.backupTo(backup_path);
    try db.removeFolder(4);
    try std.testing.expectEqual(@as(c_int, 0), try db.countForFolder(4));
    // Warm the read-only lexical reader while the folder is absent; restoreFrom
    // must close it and bump connection_serial so restored rows are visible.
    var check_hits: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "backup", 4, &check_hits, check_hits.len));
    try db.backup.restoreFrom(backup_path);
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(4));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "backup", 4, &check_hits, check_hits.len));
    var restored_claim = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    restored_claim.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&restored_claim));
    try std.testing.expect(restored_claim.claim_token != original_claim.claim_token);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_work_release(restored_claim.file_id, restored_claim.claim_token));
    const after = try db.backup.integrityCheck(false);
    try std.testing.expectEqual(@as(u32, 0), after.errors_found);

    const future_path = try fixture.path("future.sqlite");
    defer allocator.free(future_path);
    try rawExec(future_path, "CREATE TABLE files(id INTEGER PRIMARY KEY);PRAGMA user_version=99;");
    try std.testing.expectError(error.FutureSchemaVersion, db.backup.restoreFrom(future_path));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(4));

    const malformed_path = try fixture.path("malformed.sqlite");
    defer allocator.free(malformed_path);
    try rawExec(malformed_path, "CREATE TABLE files(id INTEGER PRIMARY KEY);PRAGMA user_version=8;");
    try std.testing.expectError(error.InvalidBackupSchema, db.backup.restoreFrom(malformed_path));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(4));

    const malformed_legacy_path = try fixture.path("malformed-v3.sqlite");
    defer allocator.free(malformed_legacy_path);
    try rawExec(malformed_legacy_path, "CREATE TABLE files(id INTEGER PRIMARY KEY);PRAGMA user_version=3;");
    try std.testing.expectError(error.InvalidBackupSchema, db.backup.restoreFrom(malformed_legacy_path));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(4));
}

test "concurrent search list and waveform database operations are safe" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "sounds", .default_dir);
    try writeWav(fixture.tmp.dir, "sounds/ConcurrentImpact.wav", 200, 5);
    try openFixture(&fixture);
    const sounds = try fixture.path("sounds");
    defer allocator.free(sounds);
    const file_path = try fixture.path("sounds/ConcurrentImpact.wav");
    defer allocator.free(file_path);
    try search.indexFolder(allocator, 4, sounds);

    var failed: std.atomic.Value(bool) = .init(false);
    const args = .{ &failed, file_path };
    var t1 = try std.Thread.spawn(.{}, searchWorker, .{&failed});
    var t2 = try std.Thread.spawn(.{}, listWorker, .{&failed});
    var t3 = try std.Thread.spawn(.{}, waveformWorker, args);
    t1.join();
    t2.join();
    t3.join();
    try std.testing.expect(!failed.load(.acquire));
}

fn searchWorker(failed: *std.atomic.Value(bool)) void {
    var out: [4]main_c.WSResult = undefined;
    for (0..30) |_| {
        const count = search.search(std.heap.c_allocator, "impact", null, &out, out.len) catch {
            failed.store(true, .release);
            return;
        };
        if (count == 0) {
            failed.store(true, .release);
            return;
        }
    }
}

fn listWorker(failed: *std.atomic.Value(bool)) void {
    var out: [4]main_c.WSResult = undefined;
    for (0..30) |_| {
        const count = search.listFolder(std.heap.c_allocator, 4, &out, out.len) catch {
            failed.store(true, .release);
            return;
        };
        if (count != 1) {
            failed.store(true, .release);
            return;
        }
    }
}

fn waveformWorker(failed: *std.atomic.Value(bool), path: []const u8) void {
    const values = [_]f32{ 0.25, 0.5, 0.75 };
    for (0..30) |_| {
        db.waveforms.saveWaveform(path, &values) catch {
            failed.store(true, .release);
            return;
        };
        const got = db.waveforms.getWaveform(std.heap.c_allocator, path) catch {
            failed.store(true, .release);
            return;
        } orelse {
            failed.store(true, .release);
            return;
        };
        defer std.heap.c_allocator.free(got);
        if (got.len != values.len) {
            failed.store(true, .release);
            return;
        }
    }
}

test "selective refinement cancellation preserves active metadata scan" {
    const stale_generation = main_c.ws_refinement_generation();
    _ = main_c.ws_cancel_refinement();
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_acoustic_index_pending_v2(-1, 1, stale_generation));
    try std.testing.expectEqualStrings("Cancelled", std.mem.span(main_c.ws_last_error_message()));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_clap_index_pending_v2(-1, 1, stale_generation));
    try std.testing.expectEqualStrings("Cancelled", std.mem.span(main_c.ws_last_error_message()));

    try operations.begin(42, false);
    defer operations.finish({});
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_cancel_refinement());
    try std.testing.expect(operations.status().active);
    try std.testing.expect(!operations.status().cancel_requested);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_cancel_indexing());
    try std.testing.expect(operations.status().cancel_requested);
}

test "query cancellation is sticky and isolated from legacy calls and refinement" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    const other = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(other);
    var out: [2]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_search_v2(request, "click", -1, &out, 2, 1));
    const refinement_generation = main_c.ws_refinement_generation();
    const canceller = try std.Thread.spawn(.{}, struct {
        fn run(value: *@import("query.zig").Request) void {
            main_c.ws_query_cancel(value);
        }
    }.run, .{request});
    canceller.join();
    // Cancel after the lexical stage, before hybrid dispatch. No lexical fallback.
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_search_v2(request, "click", -1, &out, 2, 0));
    try std.testing.expectEqualStrings("Cancelled", std.mem.span(main_c.ws_last_error_message()));
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_list_folder_v2(request, 1, &out, 2));
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_search_by_example_v2(request, "/missing.wav", -1, null, 0));
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_search_by_example_pcm_v2(request, null, 0, 0, 0, -1, null, 0));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_search_v2(other, "click", -1, &out, 2, 0));
    try std.testing.expectEqual(@as(c_int, 0), main_c.superseded.ws_search("click", -1, &out, 2));
    try std.testing.expectEqual(refinement_generation, main_c.ws_refinement_generation());
    _ = main_c.ws_cancel_indexing();
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_list_folder_v2(other, 1, &out, 2));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_search_v2(null, "click", -1, &out, 2, 0));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_search_v2(other, "click", -1, &out, 2, 99));

    const query = @import("query.zig");
    query.current = request;
    defer query.current = null;
    try std.testing.expectError(error.Cancelled, clap_audio.preprocessWavBytes(allocator, &.{}));
    try std.testing.expectError(error.Cancelled, fingerprint.fromSamples(allocator, &.{}));
    try std.testing.expectError(error.Cancelled, db.embeddings.streamActiveVectorTopK(allocator, &.{1}, .{}, 1));
}

test "bounded refinement discovery does not revisit the completed prefix after reopen" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.insertSyntheticBenchmarkFiles(1600);
    const model = try db.embeddings.setSemanticModel("test/pending-batches", 2);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm("test/pending-batches");
    var samples: [3][2]u64 = @splat(.{ 0, 0 });
    for (0..100) |batch| {
        // Match the coordinator: each bounded call starts without a cursor.
        // Reopen near completion so process-local state cannot hide the cost.
        if (batch == 99) {
            db.close();
            try openFixture(&fixture);
        }
        const sample: ?usize = switch (batch) {
            0 => 0,
            50 => 1,
            99 => 2,
            else => null,
        };
        if (sample) |index| {
            const before = db.pendingQueryStepsForTests();
            var elapsed: [2]i128 = .{ 0, 0 };
            for (0..30) |_| {
                var start = std.Io.Clock.awake.now(io);
                const semantic_batch = try db.embeddings.pendingSemanticFilesForModel(allocator, model, null, 16);
                elapsed[0] += start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
                defer db.embeddings.freePendingSemanticFiles(allocator, semantic_batch);
                start = std.Io.Clock.awake.now(io);
                const acoustic_batch = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, null, 16);
                elapsed[1] += start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
                defer db.embeddings.freePendingSemanticFiles(allocator, acoustic_batch);
                try std.testing.expectEqual(@as(usize, 16), semantic_batch.len);
                try std.testing.expectEqual(@as(usize, 16), acoustic_batch.len);
            }
            const after = db.pendingQueryStepsForTests();
            samples[index] = .{ (after[0] - before[0]) / 30, (after[1] - before[1]) / 30 };
            std.debug.print("pending_batch completion={d}% semantic_vm_steps={d} acoustic_vm_steps={d} semantic_mean_us={d} acoustic_mean_us={d}\n", .{ batch, samples[index][0], samples[index][1], @divTrunc(elapsed[0], 30_000), @divTrunc(elapsed[1], 30_000) });
        }
        const semantic_pending = try db.embeddings.pendingSemanticFilesForModel(allocator, model, null, 16);
        defer db.embeddings.freePendingSemanticFiles(allocator, semantic_pending);
        try std.testing.expectEqual(@as(usize, 16), semantic_pending.len);
        for (semantic_pending) |file|
            try db.embeddings.upsertSemanticEmbeddingForModel(allocator, model, file.id, file.source_content_hash, &.{ 1, 0 });

        const acoustic_pending = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, null, 16);
        defer db.embeddings.freePendingSemanticFiles(allocator, acoustic_pending);
        try std.testing.expectEqual(@as(usize, 16), acoustic_pending.len);
        for (acoustic_pending) |file|
            try db.fingerprints.recordFingerprintFailure(algorithm, file.id, file.source_content_hash, "unsupported", "fixture");
    }
    // Work may vary slightly with B-tree depth, but must not grow with 1584
    // completed rows. VM steps give a deterministic signal independent of CPU.
    for (samples[1..]) |later| {
        for (samples[0], later) |early, late| try std.testing.expect(late <= early * 2);
    }
}

test "decoder-indexed pending queues stay O(log N) for empty core probes and compressed prefixes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const model = try db.embeddings.setSemanticModel("test/decoder-index", 2);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm("test/decoder-index");

    var rows: std.ArrayList(db.ScannedFile) = .empty;
    defer {
        for (rows.items) |row| {
            allocator.free(row.path);
            allocator.free(row.relative_path);
            allocator.free(row.name);
        }
        rows.deinit(allocator);
    }
    // 400 compressed files ahead of 1 WAV in folder 1; folder 2 has 200 MP3s only.
    for (0..400) |i| {
        const path = try std.fmt.allocPrint(allocator, "/mix/c-{d:0>4}.mp3", .{i});
        const rel = try std.fmt.allocPrint(allocator, "c-{d:0>4}.mp3", .{i});
        const name = try std.fmt.allocPrint(allocator, "c-{d:0>4}.mp3", .{i});
        try rows.append(allocator, .{ .path = path, .relative_path = rel, .name = name, .search_text = "clip mp3", .duration_ms = 1000, .content_hash = @intCast(i + 1), .file_size = 100, .mtime_ns = 1 });
    }
    try rows.append(allocator, .{
        .path = try allocator.dupe(u8, "/mix/tail.wav"),
        .relative_path = try allocator.dupe(u8, "tail.wav"),
        .name = try allocator.dupe(u8, "tail.wav"),
        .search_text = "tail wav",
        .duration_ms = 1000,
        .content_hash = 9999,
        .file_size = 100,
        .mtime_ns = 1,
    });
    try db.applyFolderIndex(1, rows.items);

    var mp3_only: std.ArrayList(db.ScannedFile) = .empty;
    defer {
        for (mp3_only.items) |row| {
            allocator.free(row.path);
            allocator.free(row.relative_path);
            allocator.free(row.name);
        }
        mp3_only.deinit(allocator);
    }
    for (0..200) |i| {
        const path = try std.fmt.allocPrint(allocator, "/mp3/m-{d:0>4}.mp3", .{i});
        const rel = try std.fmt.allocPrint(allocator, "m-{d:0>4}.mp3", .{i});
        const name = try std.fmt.allocPrint(allocator, "m-{d:0>4}.mp3", .{i});
        try mp3_only.append(allocator, .{ .path = path, .relative_path = rel, .name = name, .search_text = "clip mp3", .duration_ms = 1000, .content_hash = @intCast(2000 + i), .file_size = 100, .mtime_ns = 1 });
    }
    try db.applyFolderIndex(2, mp3_only.items);

    // Probing folder 2 (all-MP3) for built_in must not scan the 200 MP3 rows.
    const empty_before = db.pendingQueryStepsForTests();
    const empty_sem = try db.embeddings.pendingSemanticFilesForModelAfter(allocator, model, 2, 1, 0, .built_in);
    defer db.embeddings.freePendingSemanticFiles(allocator, empty_sem);
    const empty_ac = try db.fingerprints.pendingFingerprintFilesAfter(allocator, algorithm, 2, 1, 0, .built_in);
    defer db.embeddings.freePendingSemanticFiles(allocator, empty_ac);
    const empty_after = db.pendingQueryStepsForTests();
    try std.testing.expectEqual(@as(usize, 0), empty_sem.len);
    try std.testing.expectEqual(@as(usize, 0), empty_ac.len);
    try std.testing.expect(empty_after[0] - empty_before[0] < 100);
    try std.testing.expect(empty_after[1] - empty_before[1] < 100);

    // Probing folder 1 (400 MP3s ahead of 1 WAV) for built_in jumps directly to tail.wav.
    const wav_before = db.pendingQueryStepsForTests();
    const wav_ac = try db.fingerprints.pendingFingerprintFilesAfter(allocator, algorithm, 1, 1, 0, .built_in);
    defer db.embeddings.freePendingSemanticFiles(allocator, wav_ac);
    const wav_after = db.pendingQueryStepsForTests();
    try std.testing.expectEqual(@as(usize, 1), wav_ac.len);
    try std.testing.expect(std.mem.endsWith(u8, wav_ac[0].path, "tail.wav"));
    try std.testing.expect(wav_after[1] - wav_before[1] < 100);

    // Probing folder 1 for host_decoded jumps directly to the first MP3.
    const mp3_before = db.pendingQueryStepsForTests();
    const mp3_ac = try db.fingerprints.pendingFingerprintFilesAfter(allocator, algorithm, 1, 1, 0, .host_decoded);
    defer db.embeddings.freePendingSemanticFiles(allocator, mp3_ac);
    const mp3_after = db.pendingQueryStepsForTests();
    try std.testing.expectEqual(@as(usize, 1), mp3_ac.len);
    try std.testing.expect(std.mem.endsWith(u8, mp3_ac[0].path, ".mp3"));
    try std.testing.expect(mp3_after[1] - mp3_before[1] < 100);
}

test "durable refinement queues retain uncommitted work and requeue changed or retried sources" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const model = try db.embeddings.setSemanticModel("test/queue-one", 2);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm("test/queue-one");
    var files = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "a wav", .duration_ms = 10, .content_hash = 11, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/b.wav", .relative_path = "b.wav", .name = "b.wav", .search_text = "b wav", .duration_ms = 10, .content_hash = 22, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/c.wav", .relative_path = "c.wav", .name = "c.wav", .search_text = "c wav", .duration_ms = 10, .content_hash = 33, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(3, &files);
    const a: i32 = @intCast((try db.inspectFile("a.wav")).?.id);
    const b: i32 = @intCast((try db.inspectFile("b.wav")).?.id);
    const c_id: i32 = @intCast((try db.inspectFile("c.wav")).?.id);
    try db.applyFolderIndex(4, &.{.{ .path = "/other.wav", .relative_path = "other.wav", .name = "other.wav", .search_text = "other wav", .duration_ms = 10, .content_hash = 55, .file_size = 1, .mtime_ns = 1 }});
    const second_model = try db.embeddings.registerSemanticModel("test/queue-two", 2);
    const second_algorithm = try db.fingerprints.ensureFingerprintAlgorithm("test/queue-two");
    try db.embeddings.recordEmbeddingFailureForModel(model, a, 11, "decode", "terminal fixture");
    try db.fingerprints.recordFingerprintFailure(algorithm, a, 11, "decode", "terminal fixture");
    try db.embeddings.upsertSemanticEmbeddingForModel(allocator, model, b, 22, &.{ 1, 0 });
    const landmarks = [_]fingerprint.Landmark{ .{ .hash = 1, .frame = 1 }, .{ .hash = 2, .frame = 2 }, .{ .hash = 3, .frame = 3 } };
    const blob = try fingerprint.serialize(allocator, &landmarks);
    defer allocator.free(blob);
    const selected = try fingerprint.selectors(allocator, &landmarks);
    defer allocator.free(selected);
    try db.fingerprints.upsertFingerprintWithEdges(algorithm, b, 22, blob, selected, &.{});

    const selected_work = try db.embeddings.pendingSemanticFilesForModel(allocator, model, 3, 16);
    try std.testing.expectEqual(@as(usize, 1), selected_work.len);
    try std.testing.expectEqual(c_id, selected_work[0].id);
    db.embeddings.freePendingSemanticFiles(allocator, selected_work);
    const generation = main_c.ws_refinement_generation();
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_cancel_refinement());
    try std.testing.expectError(error.Cancelled, acoustic.indexPendingExpected(allocator, 3, 16, generation));
    db.close();
    try openFixture(&fixture);
    const retained = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, 3, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, retained);
    try std.testing.expectEqual(@as(usize, 1), retained.len);
    try std.testing.expectEqual(c_id, retained[0].id);

    // A changed early ID returns to both queues; a relocated completed file
    // retains analysis. Neither operation consumes the selected c work.
    files[0].content_hash = 44;
    files[0].file_size = 2;
    files[0].mtime_ns = 2;
    files[1].path = "/moved/b.wav";
    try db.applyFolderIndex(3, &files);
    const resumed = try db.embeddings.pendingSemanticFilesForModel(allocator, model, 3, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, resumed);
    try std.testing.expectEqual(@as(usize, 2), resumed.len);
    try std.testing.expectEqual(a, resumed[0].id);
    try std.testing.expectEqual(c_id, resumed[1].id);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    const isolated = try db.fingerprints.pendingFingerprintFiles(allocator, second_algorithm, 3, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, isolated);
    try std.testing.expectEqual(@as(usize, 3), isolated.len);
    const isolated_semantic = try db.embeddings.pendingSemanticFilesForModel(allocator, second_model, 3, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, isolated_semantic);
    try std.testing.expectEqual(@as(usize, 3), isolated_semantic.len);

    try db.embeddings.recordEmbeddingFailureForModel(model, a, 44, "decode", "retry fixture");
    try db.fingerprints.recordFingerprintFailure(algorithm, a, 44, "decode", "retry fixture");
    // Clearing a terminal failure is an explicit retry; the same source must
    // become pending again without requiring a rescan or a model revision.
    try rawExec(fixture.db_path, "DELETE FROM embedding_failures; DELETE FROM fingerprint_failures;");
    const retried = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, 3, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, retried);
    try std.testing.expectEqual(@as(usize, 2), retried.len);
    const retried_semantic = try db.embeddings.pendingSemanticFilesForModel(allocator, model, 3, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, retried_semantic);
    try std.testing.expectEqual(@as(usize, 2), retried_semantic.len);

    try db.removeFolder(3);
    const remaining = try db.embeddings.pendingSemanticFilesForModel(allocator, model, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, remaining);
    try std.testing.expectEqual(@as(usize, 1), remaining.len);
    try std.testing.expectEqualStrings("/other.wav", remaining[0].path);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "schema 12 migration and restore rebuild pending work from canonical identities" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.insertSyntheticBenchmarkFiles(3);
    const model = try db.embeddings.setSemanticModel("test/queue-migrate", 2);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm("test/queue-migrate");
    try db.embeddings.upsertSemanticEmbeddingForModel(allocator, model, 1, 1, &.{ 1, 0 });
    try db.embeddings.recordEmbeddingFailureForModel(model, 2, 2, "decode", "terminal fixture");
    try db.fingerprints.recordFingerprintFailure(algorithm, 1, 1, "decode", "terminal fixture");
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ "PRAGMA user_version=12;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    const semantic_pending = try db.embeddings.pendingSemanticFilesForModel(allocator, model, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, semantic_pending);
    try std.testing.expectEqual(@as(usize, 1), semantic_pending.len);
    try std.testing.expectEqual(@as(i32, 3), semantic_pending[0].id);
    const acoustic_pending = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, acoustic_pending);
    try std.testing.expectEqual(@as(usize, 2), acoustic_pending.len);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);

    try rawExec(fixture.db_path, "DELETE FROM pending_embeddings; DELETE FROM pending_fingerprints; INSERT INTO pending_embeddings VALUES(1,1,0,1);");
    try std.testing.expect((try db.backup.integrityCheck(true)).errors_found > 0);
    const backup = try fixture.path("stale-queues.sqlite");
    defer allocator.free(backup);
    try db.backup.backupTo(backup);
    try db.backup.restoreFrom(backup);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    const repaired = try db.embeddings.pendingSemanticFilesForModel(allocator, model, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, repaired);
    try std.testing.expectEqual(@as(usize, 1), repaired.len);
    try std.testing.expectEqual(@as(i32, 3), repaired[0].id);
    const repaired_acoustic = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, repaired_acoustic);
    try std.testing.expectEqual(@as(usize, 2), repaired_acoustic.len);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "fast index mode uses deterministic bounded sample regions and rejects conflicting flags" {
    var small_storage: [5]u64 = undefined;
    try std.testing.expectEqual(@as(usize, 0), search.fastHashSampleOffsets(search.FAST_HASH_MAX_READ, &small_storage).len);
    const file_size = search.FAST_HASH_MAX_READ * 4 + 123;
    var storage: [5]u64 = undefined;
    const offsets = search.fastHashSampleOffsets(file_size, &storage);
    try std.testing.expectEqual(@as(usize, 5), offsets.len);
    try std.testing.expectEqual(@as(u64, 0), offsets[0]);
    try std.testing.expectEqual(file_size - search.FAST_HASH_BLOCK_SIZE, offsets[4]);
    for (offsets[0 .. offsets.len - 1], offsets[1..]) |left, right|
        try std.testing.expect(right >= left + search.FAST_HASH_BLOCK_SIZE);

    try std.testing.expectEqual(@as(u32, 1), main_c.WS_INDEX_DEEP);
    try std.testing.expectEqual(@as(u32, 2), main_c.WS_INDEX_FAST);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "instant-impact.wav", 700, 17);
    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    const root_z = try allocator.dupeSentinel(u8, root, 0);
    defer allocator.free(root_z);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_index_folder_ex(61, root_z.ptr, main_c.WS_INDEX_FAST));
    const fast_file = (try db.inspectFile("instant-impact.wav")).?;
    try std.testing.expect(fast_file.content_hash < 0);
    try std.testing.expectEqual(@as(c_int, 0), try db.duplicateCount(fast_file.content_hash));
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    try std.testing.expectEqual(@as(i64, 1), (try db.fingerprints.fingerprintStatus(algorithm_id)).pending);
    var lexical = [_]main_c.WSResult{std.mem.zeroes(main_c.WSResult)};
    try std.testing.expectEqual(@as(c_int, 1), main_c.superseded.ws_search("instant", 61, &lexical, lexical.len));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_index_folder_ex(61, root_z.ptr, main_c.WS_INDEX_DEEP));
    try std.testing.expect((try db.inspectFile("instant-impact.wav")).?.content_hash > 0);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_index_folder_ex(61, root_z.ptr, main_c.WS_INDEX_FAST | main_c.WS_INDEX_DEEP));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_index_folder_ex(61, root_z.ptr, main_c.WS_INDEX_FAST | main_c.WS_INDEX_PARALLEL));
    try std.testing.expect(main_c.ws_capabilities() & abi_c.WS_CAP_PARALLEL_SCAN != 0);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_index_folder_ex(61, root_z.ptr, 8));
}

test "removing a folder cascades FTS embeddings and failures atomically" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/remove.wav", .relative_path = "remove.wav", .name = "remove.wav", .search_text = "remove wav", .duration_ms = 100, .content_hash = 11, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/keep.wav", .relative_path = "keep.wav", .name = "keep.wav", .search_text = "keep wav", .duration_ms = 100, .content_hash = 22, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, files[0..1]);
    try db.applyFolderIndex(2, files[1..2]);
    _ = try db.embeddings.setSemanticModel("remove-test@1", 2);
    const remove_id: i32 = @intCast((try db.inspectFile("remove.wav")).?.id);
    try db.embeddings.upsertSemanticEmbedding(allocator, remove_id, 11, &.{ 1, 0 });
    try db.embeddings.recordEmbeddingFailure(remove_id, 11, "fixture", "terminal fixture");

    try db.removeFolder(1);
    try std.testing.expectEqual(@as(c_int, 0), try db.countForFolder(1));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(2));
    try std.testing.expectEqual(@as(i64, 0), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM file_embeddings;"));
    try std.testing.expectEqual(@as(i64, 0), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM embedding_failures;"));
    var results: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "remove", null, &results, results.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "keep", null, &results, results.len));
}

test "indexed exact names survive BM25 exclusion and short typos need no shared trigram" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const rows = try allocator.alloc(db.ScannedFile, 301);
    defer {
        for (rows) |row| allocator.free(row.path);
        allocator.free(rows);
    }
    for (rows, 0..) |*row, i| {
        const name = if (i == 0) try allocator.dupe(u8, "Impact.wav") else try std.fmt.allocPrint(allocator, "Impact-{d}.wav", .{i});
        row.* = .{ .path = name, .relative_path = name, .name = name, .search_text = if (i == 0) "impact wav " ++ repeatedString("irrelevant detail decoration ", 300) else "impact wav", .duration_ms = 100, .content_hash = @intCast(i + 1), .file_size = 1, .mtime_ns = 1 };
    }
    try db.applyFolderIndex(1, rows);
    const exact = (try db.inspectFile("Impact.wav")).?;
    const query = search.buildQuery("Impact.wav");
    const capped = try db.unicodeCandidates(allocator, query.slice(), .{}, 256);
    defer allocator.free(capped);
    try std.testing.expectEqual(@as(usize, 256), capped.len);
    for (capped) |row| try std.testing.expect(row.file_id != exact.id);
    var results: [16]main_c.WSResult = undefined;
    try std.testing.expect(try search.search(allocator, "Impact.wav", null, &results, results.len) > 0);
    try std.testing.expectEqual(exact.id, results[0].file_id);
    try rawExec(fixture.db_path, "UPDATE files SET name='Renamed.wav',search_text='renamed wav' WHERE relative_path='Impact.wav';");
    try std.testing.expect(try search.search(allocator, "Renamed.wav", null, &results, results.len) > 0);
    try std.testing.expectEqual(exact.id, results[0].file_id);
    const dig = [_]db.ScannedFile{.{ .path = "/dig.wav", .relative_path = "dig.wav", .name = "Dig.wav", .search_text = "dig sand", .duration_ms = 100, .content_hash = 55, .file_size = 1, .mtime_ns = 1 }};
    try db.applyFolderIndex(2, &dig);
    for ([_][]const u8{ "dog", "dgi" }) |typo| {
        try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, typo, 2, &results, results.len));
        try std.testing.expectEqualStrings("Dig.wav", resultName(&results[0]));
    }
}

test "disk staging cancels atomically and rejects competing publication" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const old = db.ScannedFile{ .path = "/old.wav", .relative_path = "old.wav", .name = "Old.wav", .search_text = "old", .duration_ms = 10, .content_hash = 10, .file_size = 1, .mtime_ns = 1 };
    try db.applyFolderIndex(1, &.{old});
    const identity = (try db.inspectFile(old.relative_path)).?;
    var stage = try db.IndexStage.init(1, null);
    defer stage.deinit();
    try std.testing.expectEqual(@as(i64, 10), (try stage.previous(old.relative_path)).?.content_hash);
    try stage.append(.{ .path = "/new.wav", .relative_path = "new.wav", .name = "New.wav", .search_text = "new", .duration_ms = 10, .content_hash = 20, .file_size = 1, .mtime_ns = 1 });
    var cancel: std.atomic.Value(bool) = .init(true);
    try std.testing.expectError(error.Cancelled, stage.publish(&cancel));
    try std.testing.expectEqual(identity.id, (try db.inspectFile(old.relative_path)).?.id);
    try std.testing.expectEqual(@as(?db.FileInfo, null), try db.inspectFile("new.wav"));
    var competing = try db.IndexStage.init(1, null);
    defer competing.deinit();
    try competing.retainUnchanged(old.relative_path);
    try db.applyFolderIndex(2, &.{.{ .path = "/other.wav", .relative_path = "other.wav", .name = "Other.wav", .search_text = "other", .duration_ms = 10, .content_hash = 30, .file_size = 1, .mtime_ns = 1 }});
    try std.testing.expectError(error.IndexSnapshotChanged, competing.publishAtRoot("/moved", null));
    try std.testing.expectEqual(identity.id, (try db.inspectFile(old.relative_path)).?.id);

    var reopened = try db.IndexStage.init(1, null);
    defer reopened.deinit();
    try reopened.retainUnchanged(old.relative_path);
    try openFixture(&fixture);
    try std.testing.expectError(error.IndexSnapshotChanged, reopened.publishAtRoot("/moved", null));
}

test "compact staging preserves retained analysis, moves roots and removes only missing identities" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const rows = [_]db.ScannedFile{
        .{ .path = "/old/nested/keep.wav", .relative_path = "nested/keep.wav", .name = "Keep.wav", .search_text = "bronze bell", .duration_ms = 1000, .content_hash = 10, .file_size = 20, .mtime_ns = 1 },
        .{ .path = "/old/change.wav", .relative_path = "change.wav", .name = "Change.wav", .search_text = "old effect", .duration_ms = 2000, .content_hash = 11, .file_size = 20, .mtime_ns = 1 },
        .{ .path = "/old/missing.wav", .relative_path = "missing.wav", .name = "Missing.wav", .search_text = "missing", .duration_ms = 3000, .content_hash = 12, .file_size = 20, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, &rows);
    const keep = (try db.inspectFile(rows[0].relative_path)).?;
    const change = (try db.inspectFile(rows[1].relative_path)).?;
    try db.applyFolderIndex(2, &.{.{ .path = "/other.wav", .relative_path = "other.wav", .name = "Other.wav", .search_text = "other", .duration_ms = 10, .content_hash = 13, .file_size = 20, .mtime_ns = 1 }});
    _ = try db.embeddings.setSemanticModel("test/compact-stage", 2);
    for ([_]db.FileInfo{ keep, change }) |file| {
        try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(file.id), file.content_hash, &.{ 1, 0 });
        try db.waveforms.storeWaveformTiers(@intCast(file.id), file.content_hash, file.file_size, file.mtime_ns, 3, "universal", null);
    }
    var stage = try db.IndexStage.init(1, null);
    defer stage.deinit();
    try stage.retainUnchanged(rows[0].relative_path);
    var changed = rows[1];
    changed.path = "/new/change.wav";
    changed.content_hash = 99;
    changed.mtime_ns = 2;
    changed.search_text = "new effect";
    try stage.append(changed);
    try stage.append(.{ .path = "/new/added.wav", .relative_path = "added.wav", .name = "Added.wav", .search_text = "new", .duration_ms = 10, .content_hash = 100, .file_size = 20, .mtime_ns = 1 });
    try stage.publishAtRoot("/new/", null);
    const kept = (try db.inspectFile(rows[0].relative_path)).?;
    const updated = (try db.inspectFile(rows[1].relative_path)).?;
    try std.testing.expectEqual(keep.id, kept.id);
    try std.testing.expectEqual(change.id, updated.id);
    try std.testing.expectEqual(@as(i64, 99), updated.content_hash);
    try std.testing.expectEqual(@as(?db.FileInfo, null), try db.inspectFile("missing.wav"));
    try std.testing.expectEqual(@as(c_int, 3), try db.countForFolder(1));
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(2));
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(@as(i64, 1), (try db.waveforms.waveformCacheStatus()).universal_count);
    var results: [1]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "bronze bell", 1, &results, results.len));
    try std.testing.expectEqualStrings("/new/nested" ++ std.fs.path.sep_str ++ "keep.wav", std.mem.sliceTo(&results[0].path, 0));
    try std.testing.expectEqual(@as(i32, 1000), results[0].duration_ms);
    var ambiguous = try db.IndexStage.init(1, null);
    defer ambiguous.deinit();
    try ambiguous.retainUnchanged(rows[0].relative_path);
    try std.testing.expectError(error.DuplicateRelativePath, ambiguous.retainUnchanged(rows[0].relative_path));
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "cancellation during retained and verified move publication rolls back moves and removals" {
    const Hooks = struct {
        var cancel: std.atomic.Value(bool) = .init(false);
        fn install(handle: ?*db.c.sqlite3, _: [*c][*c]u8, _: ?*const db.c.sqlite3_api_routines) callconv(.c) c_int {
            return db.c.sqlite3_create_function_v2(handle, "ws_test_stage_cancel", 0, db.c.SQLITE_UTF8, null, stop, null, null, null);
        }
        fn stop(context: ?*db.c.sqlite3_context, _: c_int, _: [*c]?*db.c.sqlite3_value) callconv(.c) void {
            cancel.store(true, .release);
            db.c.sqlite3_result_null(context);
        }
    };
    Hooks.cancel.store(false, .release);
    const extension: *const fn () callconv(.c) void = @ptrCast(&Hooks.install);
    try std.testing.expectEqual(@as(c_int, db.c.SQLITE_OK), db.c.sqlite3_auto_extension(extension));
    defer _ = db.c.sqlite3_cancel_auto_extension(extension);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.applyFolderIndex(1, &.{
        .{ .path = "/old/a.wav", .relative_path = "a.wav", .name = "A.wav", .search_text = "alpha", .duration_ms = 10, .content_hash = 1, .file_size = 1, .mtime_ns = 1, .sha256 = @as([32]u8, @splat(7)) },
        .{ .path = "/old/b.wav", .relative_path = "b.wav", .name = "B.wav", .search_text = "beta", .duration_ms = 10, .content_hash = 2, .file_size = 1, .mtime_ns = 1 },
    });
    try rawExec(fixture.db_path, "CREATE TRIGGER ws_test_stage_cancel AFTER UPDATE OF path ON files BEGIN SELECT ws_test_stage_cancel(); END;");
    var stage = try db.IndexStage.init(1, null);
    defer stage.deinit();
    try stage.retainUnchanged("a.wav");
    try std.testing.expectError(error.Cancelled, stage.publishAtRoot("/moved", &Hooks.cancel));
    try std.testing.expect(Hooks.cancel.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 2), try db.countForFolder(1));
    var results: [1]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "alpha", 1, &results, results.len));
    try std.testing.expectEqualStrings("/old/a.wav", std.mem.sliceTo(&results[0].path, 0));
    Hooks.cancel.store(false, .release);
    var verified = try db.IndexStage.init(1, null);
    defer verified.deinit();
    try verified.append(.{ .path = "/old/renamed.wav", .relative_path = "renamed.wav", .name = "Renamed.wav", .search_text = "alpha", .duration_ms = 10, .content_hash = 1, .file_size = 1, .mtime_ns = 1, .sha256 = @as([32]u8, @splat(7)) });
    try std.testing.expectError(error.Cancelled, verified.publishAtRoot("/old", &Hooks.cancel));
    try std.testing.expect(Hooks.cancel.load(.acquire));
    try std.testing.expectEqual(@as(c_int, 2), try db.countForFolder(1));
    try std.testing.expectEqual(@as(?db.FileInfo, null), try db.inspectFile("renamed.wav"));
    try std.testing.expect((try db.inspectFile("a.wav")) != null);
}

test "lexical search reads the committed snapshot while index publication is paused" {
    // A SQLite trigger pauses the actual publication transaction. A search must
    // finish before we release it, proving readers do not wait for the writer.
    const State = struct {
        var active: ?*@This() = null;
        mutex: sync.Mutex = .{},
        condition: sync.Condition = .{},
        entered: bool = false,
        released: bool = false,
        reader_done: std.atomic.Value(bool) = .init(false),
        reader_count: usize = 0,
        err: ?anyerror = null,
        stage: ?*db.IndexStage = null,

        fn install(handle: ?*db.c.sqlite3, _: [*c][*c]u8, _: ?*const db.c.sqlite3_api_routines) callconv(.c) c_int {
            return db.c.sqlite3_create_function_v2(handle, "ws_test_index_pause", 0, db.c.SQLITE_UTF8, active, pause, null, null, null);
        }
        fn pause(context: ?*db.c.sqlite3_context, _: c_int, _: [*c]?*db.c.sqlite3_value) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(db.c.sqlite3_user_data(context).?));
            self.mutex.lock();
            defer self.mutex.unlock();
            self.entered = true;
            self.condition.broadcast();
            while (!self.released) self.condition.wait(&self.mutex);
            db.c.sqlite3_result_null(context);
        }
        fn publish(self: *@This()) void {
            self.stage.?.publish(null) catch |err| {
                self.err = err;
            };
        }
        fn read(self: *@This()) void {
            var results: [2]main_c.WSResult = undefined;
            self.reader_count = search.search(std.heap.c_allocator, "bronze bell", null, &results, results.len) catch 0;
            self.reader_done.store(true, .release);
        }
    };
    var state = State{};
    State.active = &state;
    defer State.active = null;
    const extension: *const fn () callconv(.c) void = @ptrCast(&State.install);
    try std.testing.expectEqual(@as(c_int, db.c.SQLITE_OK), db.c.sqlite3_auto_extension(extension));
    defer _ = db.c.sqlite3_cancel_auto_extension(extension);
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const old = db.ScannedFile{ .path = "/old.wav", .relative_path = "old.wav", .name = "Old.wav", .search_text = "bronze bell", .duration_ms = 10, .content_hash = 1, .file_size = 1, .mtime_ns = 1 };
    try db.applyFolderIndex(1, &.{old});
    try rawExec(fixture.db_path, "CREATE TRIGGER ws_test_pause BEFORE UPDATE ON files BEGIN SELECT ws_test_index_pause(); END;");
    var stage = try db.IndexStage.init(1, null);
    defer stage.deinit();
    var changed = old;
    changed.search_text = "nylon chord";
    changed.mtime_ns = 2;
    changed.content_hash = 2;
    try stage.append(changed);
    state.stage = &stage;
    const publisher = try std.Thread.spawn(.{}, State.publish, .{&state});
    state.mutex.lock();
    while (!state.entered) state.condition.wait(&state.mutex);
    state.mutex.unlock();
    const reader = try std.Thread.spawn(.{}, State.read, .{&state});
    // Generous deadlock backstop; the assertion is snapshot availability, not
    // a performance threshold. Release both threads before asserting on failure.
    const deadline = std.Io.Clock.awake.now(io).addDuration(.fromSeconds(2));
    while (!state.reader_done.load(.acquire) and std.Io.Clock.awake.now(io).nanoseconds < deadline.nanoseconds)
        try std.Io.sleep(io, .fromMilliseconds(1), .awake);
    const read_before_commit = state.reader_done.load(.acquire);
    state.mutex.lock();
    state.released = true;
    state.condition.broadcast();
    state.mutex.unlock();
    publisher.join();
    reader.join();
    try std.testing.expect(read_before_commit);
    try std.testing.expectEqual(@as(usize, 1), state.reader_count);
    if (state.err) |err| return err;
    var results: [2]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "nylon chord", null, &results, results.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "bronze bell", null, &results, results.len));
}

test "keyset browse preserves NOCASE ties without missing or duplicating rows" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const names = [_][]const u8{ "Alpha.wav", "alpha.wav", "Beta.wav", "beta.wav", "Gamma.wav", "Café.wav", "Zeta.wav", repeatedString("猫", 90) ++ ".wav" };
    var rows: [names.len]db.ScannedFile = undefined;
    for (names, &rows, 0..) |name, *row, i| row.* = .{ .path = name, .relative_path = name, .name = name, .search_text = name, .duration_ms = 10, .content_hash = @intCast(i + 1), .file_size = 1, .mtime_ns = 1 };
    try db.applyFolderIndex(1, &rows);
    const all = try db.listFolder(allocator, 1, 100);
    defer allocator.free(all);
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    var page: [3]main_c.WSResult = undefined;
    var after_name: [256]u8 = @splat(0);
    var after_id: i32 = 0;
    var seen: usize = 0;
    while (true) {
        const count = main_c.ws_list_folder_page_v2(request, 1, if (seen == 0) null else @ptrCast(&after_name), after_id, &page, page.len);
        try std.testing.expect(count >= 0);
        if (count == 0) break;
        for (page[0..@intCast(count)]) |result| {
            try std.testing.expect(seen < all.len);
            try std.testing.expectEqual(all[seen].file_id, result.file_id);
            seen += 1;
        }
        after_name = page[@intCast(count - 1)].name;
        after_id = page[@intCast(count - 1)].file_id;
    }
    try std.testing.expectEqual(all.len, seen);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_list_folder_page_v2(request, 1, null, 0, &page, 1001));
    main_c.ws_query_cancel(request);
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_list_folder_page_v2(request, 1, null, 0, &page, page.len));
}

test "derived counters survive rollback source changes and checked compaction without rewriting live pages" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try rawExec(fixture.db_path, "PRAGMA page_size=4096; CREATE TABLE reserve(id INTEGER); DROP TABLE reserve;");
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/one.wav", .relative_path = "one.wav", .name = "One.wav", .search_text = "one", .duration_ms = 10, .content_hash = 10, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/two.wav", .relative_path = "two.wav", .name = "Two.wav", .search_text = "two", .duration_ms = 10, .content_hash = 20, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, &files);
    const one: i32 = @intCast((try db.inspectFile("one.wav")).?.id);
    const two: i32 = @intCast((try db.inspectFile("two.wav")).?.id);
    _ = try db.embeddings.setSemanticModel("test/counts", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, one, 10, &.{ 1, 0 });
    try db.embeddings.recordEmbeddingFailure(two, 20, "decode", "fixture");
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const blob = try fingerprint.serialize(allocator, &.{.{ .hash = 17, .frame = 1 }});
    defer allocator.free(blob);
    try db.fingerprints.upsertFingerprint(algorithm, one, 10, blob, &.{17});
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm);
    try db.fingerprints.recordFingerprintFailure(algorithm, two, 20, "decode", "fixture");
    try db.waveforms.storeWaveformTiers(one, 10, 1, 1, 3, "universal", "detail");
    try db.waveforms.recordWaveformFailure(two, 20, 1, 1, null, true, "fixture");
    try std.testing.expectEqual(@as(i64, 0), (try db.waveforms.waveformCacheStatus()).pending_count);
    try std.testing.expectEqual(@as(i64, 0), (try db.embeddings.semanticStatus()).pending_count);
    try std.testing.expectEqual(@as(i64, 0), (try db.fingerprints.fingerprintStatus(algorithm)).pending);
    try rawExec(fixture.db_path, "PRAGMA foreign_keys=ON; BEGIN; DELETE FROM file_embeddings; DELETE FROM file_fingerprints; UPDATE waveform_tiers SET detailed_blob=NULL,detailed_bytes=0; ROLLBACK;");
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    const compact = try fixture.path("compact.db");
    defer allocator.free(compact);
    try db.backup.compactTo(compact);
    try std.testing.expectEqual(@as(i64, 4096), try rawScalar(fixture.db_path, "PRAGMA page_size;"));
    try std.testing.expectEqual(@as(i64, 16384), try rawScalar(compact, "PRAGMA page_size;"));
    try std.testing.expectError(error.PathAlreadyExists, db.backup.compactTo(compact));
    try rawExec(fixture.db_path, "PRAGMA foreign_keys=ON; UPDATE files SET content_hash=99,file_size=2,mtime_ns=2 WHERE relative_path='one.wav';");
    try std.testing.expectEqual(@as(i64, 1), (try db.waveforms.waveformCacheStatus()).pending_count);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).pending_count);
    try std.testing.expectEqual(@as(i64, 1), (try db.fingerprints.fingerprintStatus(algorithm)).pending);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    try db.backup.restoreFrom(compact);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try rawExec(fixture.db_path, "UPDATE catalog_stats SET universal_bytes=universal_bytes+1000;");
    try std.testing.expect((try db.backup.integrityCheck(true)).errors_found > 0);
    const damaged = try fixture.path("recuentos dañados.db");
    defer allocator.free(damaged);
    // Saving over an earlier backup replaces it.
    try db.backup.backupTo(damaged);
    try db.backup.backupTo(damaged);
    try db.backup.restoreFrom(damaged);
    try std.testing.expectEqual(@as(i64, 9), (try db.waveforms.waveformCacheStatus()).universal_bytes);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "graded controlled hybrid fixture and nDCG guard ranking quality" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try std.testing.expect(try @import("optimization_bench.zig").qualityBench(io) >= 0.95);
}

test "bilingual lexical judgments protect ranking, recall and negative queries" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try db.open(allocator, fixture.db_path);
    const quality = try @import("optimization_bench.zig").lexicalQualityBench();
    try std.testing.expect(quality.ndcg >= 0.99);
    try std.testing.expectEqual(@as(f64, 1), quality.recall);
    try std.testing.expectEqual(@as(usize, 0), quality.false_positives);
}

test "WSResult C ABI layout remains stable and negative counts are rejected" {
    try std.testing.expectEqual(@as(usize, 0), @offsetOf(main_c.WSResult, "file_id"));
    try std.testing.expectEqual(@as(usize, 4), @offsetOf(main_c.WSResult, "folder_id"));
    try std.testing.expectEqual(@as(usize, 8), @offsetOf(main_c.WSResult, "path"));
    try std.testing.expectEqual(@as(usize, 1032), @offsetOf(main_c.WSResult, "name"));
    try std.testing.expectEqual(@as(usize, 1288), @offsetOf(main_c.WSResult, "duration_ms"));
    try std.testing.expectEqual(@as(usize, 1296), @offsetOf(main_c.WSResult, "content_hash"));
    try std.testing.expectEqual(@as(usize, 1304), @sizeOf(main_c.WSResult));
    try std.testing.expectEqual(@sizeOf(abi_c.WSResult), @sizeOf(main_c.WSResult));
    try std.testing.expectEqual(@alignOf(abi_c.WSResult), @alignOf(main_c.WSResult));
    var out: [1]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(c_int, -1), main_c.superseded.ws_search("x", -1, &out, -1));
    var samples: [1]f32 = undefined;
    try std.testing.expectEqual(@as(c_int, -1), main_c.superseded.ws_waveform("/none", &samples, -1));
}

test "sampled identities verify complete bytes instead of confirming different middle content" {
    const identity = @import("file_identity.zig");
    const reader_module = @import("audio_file.zig");
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const payload_bytes = 18 * 1024 * 1024;
    const bytes = try allocator.alloc(u8, 44 + payload_bytes);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], 36 + payload_bytes, .little);
    @memcpy(bytes[8..20], "WAVEfmt \x10\x00\x00\x00");
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 1, .little);
    std.mem.writeInt(u32, bytes[24..28], 48000, .little);
    std.mem.writeInt(u32, bytes[28..32], 96000, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], payload_bytes, .little);
    try fixture.tmp.dir.createDir(io, "sounds", .default_dir);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/a.wav", .data = bytes });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/c.wav", .data = bytes });
    bytes[9 * 1024 * 1024 + 12345] = 7;
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/b.wav", .data = bytes });
    try openFixture(&fixture);
    const root = try fixture.path("sounds");
    defer allocator.free(root);
    try search.indexFolder(allocator, 81, root);
    const a = (try db.inspectFile("a.wav")).?;
    const b = (try db.inspectFile("b.wav")).?;
    const c_file = (try db.inspectFile("c.wav")).?;
    try std.testing.expectEqual(a.content_hash, b.content_hash);
    try std.testing.expectEqual(a.content_hash, c_file.content_hash);
    try std.testing.expect(a.content_hash < 0);
    try std.testing.expectEqual(identity.Kind.sampled, a.identity_kind);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_duplicate_count(a.content_hash));
    var info = std.mem.zeroes(main_c.WSFileIdentity);
    info.struct_size = @sizeOf(main_c.WSFileIdentity);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_file_identity_v1(@intCast(a.id), &info));
    try std.testing.expectEqual(@as(u32, 2), info.kind);
    try std.testing.expectEqual(@as(u32, 1), info.algorithm);
    try std.testing.expectEqual(@sizeOf(abi_c.WSFileIdentity), @sizeOf(main_c.WSFileIdentity));
    try std.testing.expectEqual(@sizeOf(abi_c.WSDuplicateVerification), @sizeOf(main_c.WSDuplicateVerification));
    try std.testing.expectEqual(@sizeOf(abi_c.WSFingerprintStorageResult), @sizeOf(main_c.WSFingerprintStorageResult));
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    var verified = std.mem.zeroes(main_c.WSDuplicateVerification);
    verified.struct_size = @sizeOf(main_c.WSDuplicateVerification);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_duplicate_verify_v1(request, @intCast(a.id), &verified));
    try std.testing.expectEqual(@as(u32, 3), verified.candidate_count);
    try std.testing.expectEqual(@as(u32, 2), verified.verified_count);
    try std.testing.expect(verified.source_bytes_read > bytes.len * 2);

    // Interrupt after actual file I/O, before any result can be published.
    const Hooks = struct {
        var active_request: ?*@import("query.zig").Request = null;
        var limit: u64 = 0;
        fn cancelAfterReads() void {
            if (reader_module.bytes_read.?.* >= limit) active_request.?.cancel();
        }
        var dir: std.Io.Dir = undefined;
        var failure: ?anyerror = null;
        var replaced = false;
        fn replaceAfterReads() void {
            if (!replaced and reader_module.bytes_read.?.* >= limit) {
                replaced = true;
                dir.rename("sounds/replacement.wav", dir, "sounds/a.wav", io) catch |err| {
                    failure = err;
                };
            }
        }
    };
    Hooks.active_request = request;
    Hooks.limit = 20 * 1024 * 1024;
    reader_module.Testing.after_read = Hooks.cancelAfterReads;
    defer reader_module.Testing.after_read = null;
    verified.verified_count = 99;
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_duplicate_verify_v1(request, @intCast(a.id), &verified));
    try std.testing.expectEqual(@as(u32, 99), verified.verified_count);
    reader_module.Testing.after_read = null;

    // Replacing the path with equal bytes/size/mtime must still invalidate the
    // active descriptor's confirmation; an inode change is not a relocation.
    bytes[9 * 1024 * 1024 + 12345] = 0;
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/replacement.wav", .data = bytes });
    {
        const replacement = try fixture.tmp.dir.openFile(io, "sounds/replacement.wav", .{ .mode = .read_write });
        defer replacement.close(io);
        try replacement.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = a.mtime_ns } } });
    }
    const fresh = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(fresh);
    Hooks.dir = fixture.tmp.dir;
    reader_module.Testing.after_read = Hooks.replaceAfterReads;
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_duplicate_verify_v1(fresh, @intCast(a.id), &verified));
    try std.testing.expect(Hooks.replaced);
    try std.testing.expect(Hooks.failure == null);
    try std.testing.expectEqual(@as(u32, 99), verified.verified_count);
    reader_module.Testing.after_read = null;
    try search.indexFolderWithOptions(allocator, 81, root, .{ .deep = true });
    const deep_a = (try db.inspectFile("a.wav")).?;
    const deep_b = (try db.inspectFile("b.wav")).?;
    try std.testing.expectEqual(a.id, deep_a.id);
    try std.testing.expectEqual(identity.Kind.full, deep_a.identity_kind);
    try std.testing.expect(deep_a.content_hash > 0 and deep_a.content_hash != deep_b.content_hash);
    try std.testing.expectEqual(@as(c_int, 2), main_c.ws_duplicate_count(deep_a.content_hash));
    // Metadata-only changes are byte changes; identical PCM is not exact identity.
    bytes[9 * 1024 * 1024 + 12345] = 7;
    const metadata_bytes = try allocator.alloc(u8, bytes.len + 24);
    defer allocator.free(metadata_bytes);
    @memcpy(metadata_bytes[0..bytes.len], bytes);
    std.mem.writeInt(u32, metadata_bytes[4..8], @intCast(metadata_bytes.len - 8), .little);
    const metadata = metadata_bytes[bytes.len..];
    @memcpy(metadata[0..4], "LIST");
    std.mem.writeInt(u32, metadata[4..8], 16, .little);
    @memcpy(metadata[8..16], "INFOISFT");
    std.mem.writeInt(u32, metadata[16..20], 4, .little);
    @memcpy(metadata[20..24], "edit");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/b.wav", .data = metadata_bytes });
    try search.indexFolderWithOptions(allocator, 81, root, .{ .deep = true });
    try std.testing.expect((try db.inspectFile("b.wav")).?.content_hash != deep_b.content_hash);
}

test "verified rename retains ID, embeddings, fingerprints and retimed waveform tiers" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try fixture.tmp.dir.createDirPath(io, "sounds/nested");
    try writeWav(fixture.tmp.dir, "sounds/old.wav", 500, 19);
    const root = try fixture.path("sounds");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    const old = (try db.inspectFile("old.wav")).?;
    _ = try db.embeddings.setSemanticModel("move-proof", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(old.id), old.content_hash, &.{ 1, 0 });
    _ = try acoustic.indexPending(allocator, 1, 1);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const before_acoustic = try db.fingerprints.fingerprintStatus(algorithm_id);
    const config = waveform.types.WSWaveformAnalyzerConfig{
        .struct_size = @sizeOf(waveform.types.WSWaveformAnalyzerConfig),
        .version = 1,
        .purpose = waveform.PURPOSE_DETAILED,
        .flags = waveform.FLAG_LOUDNESS,
        .backend = waveform.BACKEND_PORTABLE,
        .reserved0 = 0,
        .sample_rate = 8000,
        .total_frames = 1,
        .channel_count = 1,
        .reserved1 = 0,
        .source_file_size = old.file_size,
        .source_mtime_ns = old.mtime_ns,
        .source_content_hash = old.content_hash,
        .reserved = .{ 0, 0 },
    };
    const analyzer = try waveform.Analyzer.create(allocator, config);
    defer analyzer.deinit();
    const sample = [_]f32{0.25};
    try analyzer.push(.{ .struct_size = @sizeOf(waveform.types.WSWaveformPCMBuffer), .version = 1, .layout = waveform.LAYOUT_INTERLEAVED, .channel_count = 1, .frame_count = 1, .interleaved = &sample, .planes = null, .reserved = .{ 0, 0 } });
    const result = try analyzer.finish();
    defer result.deinit();
    const blob = try allocator.alloc(u8, try waveform.serializedSize(result, waveform.TIER_UNIVERSAL));
    defer allocator.free(blob);
    _ = try waveform.serialize(result, waveform.TIER_UNIVERSAL, blob);
    try db.waveforms.storeWaveformTiers(@intCast(old.id), old.content_hash, old.file_size, old.mtime_ns, 3, blob, null);
    try fixture.tmp.dir.rename("sounds/old.wav", fixture.tmp.dir, "sounds/nested/new.wav", io);
    var moved = try fixture.tmp.dir.openFile(io, "sounds/nested/new.wav", .{ .mode = .read_write });
    defer moved.close(io);
    try moved.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old.mtime_ns + std.time.ns_per_s } } });
    // A hash-mode change rebinds analysis without recomputing it after complete
    // byte verification. Deep/normal identity strength still follows the mode.
    try search.indexFolder(allocator, 1, root);
    const current = (try db.inspectFile("nested/new.wav")).?;
    try std.testing.expectEqual(old.id, current.id);
    try std.testing.expect(current.content_hash > 0);
    try std.testing.expectEqual(@import("file_identity.zig").Kind.full, current.identity_kind);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(before_acoustic.indexed, (try db.fingerprints.fingerprintStatus(algorithm_id)).indexed);
    var loaded: [4096]u8 = undefined;
    const len = (try db.waveforms.loadWaveformTierBlob(@intCast(old.id), false, &loaded)).?;
    const restored = try waveform.deserialize(allocator, loaded[0..len]);
    defer restored.deinit();
    try std.testing.expectEqual(current.mtime_ns, restored.source_mtime_ns);
    try std.testing.expectEqual(current.content_hash, restored.source_content_hash);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    var output: main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_file_lookup_v1(@intCast(old.id), &output));
    try std.testing.expect(std.mem.endsWith(u8, std.mem.sliceTo(&output.path, 0), std.fs.path.sep_str ++ "nested" ++ std.fs.path.sep_str ++ "new.wav"));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_file_lookup_v1(2_000_000_000, &output));
    try openFixture(&fixture);
    try std.testing.expectEqual(old.id, (try db.inspectFile("nested/new.wav")).?.id);
    try writeWav(fixture.tmp.dir, "sounds/nested/new.wav", 750, 41);
    try search.indexFolder(allocator, 1, root);
    try std.testing.expectEqual(@as(i64, 0), (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(@as(i64, 0), (try db.fingerprints.fingerprintStatus(algorithm_id)).indexed);
    try std.testing.expectEqual(@as(?usize, null), try db.waveforms.loadWaveformTierBlob(@intCast(old.id), false, &loaded));
}

test "move matching rejects copies, duplicate ambiguity and absent proofs atomically" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const proof: [32]u8 = @splat(7);
    const rows = [_]db.ScannedFile{
        .{ .path = "/root/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "a", .duration_ms = 1, .content_hash = -7, .file_size = 3, .mtime_ns = 1, .sha256 = proof },
        .{ .path = "/root/unknown.wav", .relative_path = "unknown.wav", .name = "unknown.wav", .search_text = "unknown", .duration_ms = 1, .content_hash = -7, .file_size = 3, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, &rows);
    const a = (try db.inspectFile("a.wav")).?;
    var stage = try db.IndexStage.init(1, null);
    defer stage.deinit();
    try stage.retainUnchanged("a.wav");
    try stage.retainUnchanged("unknown.wav");
    var copy = rows[0];
    copy.path = "/root/copy.wav";
    copy.relative_path = "copy.wav";
    copy.name = "copy.wav";
    try stage.append(copy);
    try stage.publishAtRoot("/root", null);
    const copied = (try db.inspectFile("copy.wav")).?;
    try std.testing.expect(a.id != copied.id);
    var ambiguous = try db.IndexStage.init(1, null);
    defer ambiguous.deinit();
    copy.path = "/root/new.wav";
    copy.relative_path = "new.wav";
    copy.name = "new.wav";
    try ambiguous.append(copy);
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, ambiguous.publishAtRoot("/root", &cancel));
    try std.testing.expectEqual(a.id, (try db.inspectFile("a.wav")).?.id);
    // A fresh staging call after cancellation sees both old duplicate sources.
    var retried = try db.IndexStage.init(1, null);
    defer retried.deinit();
    try retried.append(copy);
    try retried.publishAtRoot("/root", null);
    const fresh = (try db.inspectFile("new.wav")).?;
    try std.testing.expect(fresh.id != a.id and fresh.id != copied.id);
    // A same-sized sampled hash is not a proof; even a unique match gets no ID.
    var unproven = try db.IndexStage.init(1, null);
    defer unproven.deinit();
    copy.sha256 = null;
    copy.path = "/root/other.wav";
    copy.relative_path = "other.wav";
    try unproven.append(copy);
    try unproven.publishAtRoot("/root", null);
    try std.testing.expect(fresh.id != (try db.inspectFile("other.wav")).?.id);
    // Cross-library moves never adopt a row from another folder snapshot.
    const other_id = (try db.inspectFile("other.wav")).?.id;
    copy.path = "/other-library/other.wav";
    copy.sha256 = proof;
    var cross = try db.IndexStage.init(2, null);
    defer cross.deinit();
    try cross.append(copy);
    try cross.publishAtRoot("/other-library", null);
    try std.testing.expect((try db.lookupFile(0, copy.path)).?.file_id != other_id);
    try std.testing.expect((try db.lookupFile(@intCast(other_id), null)) != null);
}

test "background full-byte proof protects fast-mode moves from sampled collisions" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try fixture.tmp.dir.createDirPath(io, "sounds");
    try writeWav(fixture.tmp.dir, "sounds/a.wav", 70_000, 9);
    const root = try fixture.path("sounds");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    const old = (try db.inspectFile("a.wav")).?;
    const cancellation = @import("cancellation.zig");
    const token = cancellation.begin();
    defer cancellation.end();
    var bytes: u64 = 0;
    @import("audio_file.zig").bytes_read = &bytes;
    defer @import("audio_file.zig").bytes_read = null;
    _ = cancellation.cancel();
    try std.testing.expectError(error.Cancelled, db.captureMoveIdentity(@intCast(old.id), old.content_hash, token));
    try std.testing.expectEqual(@as(u64, 0), bytes);
    // Native waveform publication establishes the same proof for every host-
    // decoded format, without changing the fast content hash or requiring CLAP.
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_tiers_store(@intCast(old.id), old.content_hash, old.file_size, old.mtime_ns, 3, "universal", 9, null, 0));
    try std.testing.expectEqual(@as(u64, @intCast(old.file_size)), bytes);
    const baseline_bytes = bytes;
    bytes = 0;
    try fixture.tmp.dir.rename("sounds/a.wav", fixture.tmp.dir, "sounds/b.wav", io);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    try std.testing.expectEqual(old.id, (try db.inspectFile("b.wav")).?.id);
    const rename_bytes = bytes;
    bytes = 0;
    var file = try fixture.tmp.dir.openFile(io, "sounds/b.wav", .{ .mode = .read_write });
    defer file.close(io);
    try file.writePositionalAll(io, &.{ 55, 66 }, 150_000);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = old.mtime_ns } } });
    try fixture.tmp.dir.rename("sounds/b.wav", fixture.tmp.dir, "sounds/c.wav", io);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    const different = (try db.inspectFile("c.wav")).?;
    try std.testing.expectEqual(old.content_hash, different.content_hash);
    try std.testing.expect(old.id != different.id);
    std.debug.print("move proof: source_bytes={d}, baseline_bytes={d}, rename_reader_bytes={d}, collision_reader_bytes={d}; sampled collision rejected\n", .{ old.file_size, baseline_bytes, rename_bytes, bytes });
}

test "schema 14 migration preserves analysis but does not invent move proofs" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try fixture.tmp.dir.createDirPath(io, "sounds");
    try writeWav(fixture.tmp.dir, "sounds/old.wav", 100, 9);
    const root = try fixture.path("sounds");
    defer allocator.free(root);
    try search.indexFolder(allocator, 1, root);
    const old = (try db.inspectFile("old.wav")).?;
    _ = try db.embeddings.setSemanticModel("migration-proof", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(old.id), old.content_hash, &.{ 1, 0 });
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("move_schema.zig").dropForTests ++ "PRAGMA user_version=14;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try fixture.tmp.dir.rename("sounds/old.wav", fixture.tmp.dir, "sounds/new.wav", io);
    try search.indexFolder(allocator, 1, root);
    try std.testing.expect(old.id != (try db.inspectFile("new.wav")).?.id);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "replaced or unavailable scan roots cannot publish deletions" {
    const Hooks = struct {
        var dir: std.Io.Dir = undefined;
        var fired = false;
        var failure: ?anyerror = null;
        fn replaceRoot() void {
            if (fired) return;
            fired = true;
            dir.rename("sounds", dir, "disconnected", io) catch |err| {
                failure = err;
                return;
            };
            dir.createDirPath(io, "sounds") catch |err| {
                failure = err;
            };
        }
    };
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try fixture.tmp.dir.createDirPath(io, "sounds");
    try writeWav(fixture.tmp.dir, "sounds/keep.wav", 100, 4);
    const root = try fixture.path("sounds");
    defer allocator.free(root);
    try search.indexFolder(allocator, 1, root);
    const old = (try db.inspectFile("keep.wav")).?;
    try writeWav(fixture.tmp.dir, "sounds/new.wav", 70_000, 8);
    Hooks.dir = fixture.tmp.dir;
    Hooks.fired = false;
    Hooks.failure = null;
    @import("audio_file.zig").Testing.after_read = Hooks.replaceRoot;
    defer @import("audio_file.zig").Testing.after_read = null;
    // Windows refuses to rename a folder while the scan holds it open.
    const locked = @import("builtin").os.tag == .windows;
    const scan = search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    if (locked) try scan else try std.testing.expectError(error.FileChangedDuringScan, scan);
    try std.testing.expect(Hooks.fired and (Hooks.failure != null) == locked);
    try std.testing.expectEqual(old.id, (try db.inspectFile("keep.wav")).?.id);
    try std.testing.expectEqual(@as(c_int, if (locked) 2 else 1), try db.countForFolder(1));
}

test "subtree rescans publish changes below their directories and retain the rest" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    for ([_][]const u8{ "lib/a", "lib/b/sub", "lib/a-b" }) |dir| try fixture.tmp.dir.createDirPath(io, dir);
    try writeWav(fixture.tmp.dir, "lib/a/one.wav", 100, 1);
    try writeWav(fixture.tmp.dir, "lib/a/two.wav", 100, 2);
    try writeWav(fixture.tmp.dir, "lib/a-b/sibling.wav", 100, 3);
    try writeWav(fixture.tmp.dir, "lib/b/three.wav", 100, 4);
    try writeWav(fixture.tmp.dir, "lib/b/sub/four.wav", 100, 5);
    try writeWav(fixture.tmp.dir, "lib/root.wav", 100, 6);
    const root = try fixture.path("lib");
    defer allocator.free(root);
    // A deep scan records the complete-content proofs moves rely on.
    try search.indexFolderWithOptions(allocator, 1, root, .{ .deep = true });
    const four = (try db.inspectFile("b/sub/four.wav")).?;
    const three = (try db.inspectFile("b/three.wav")).?;
    const sibling = (try db.inspectFile("a-b/sibling.wav")).?;

    try fixture.tmp.dir.deleteFile(io, "lib/a/one.wav");
    try writeWav(fixture.tmp.dir, "lib/a/new.wav", 100, 7);
    try fixture.tmp.dir.rename("lib/b/sub/four.wav", fixture.tmp.dir, "lib/a/moved.wav", io);
    // Outside the rescanned directories, even a real edit is not observed.
    try writeWav(fixture.tmp.dir, "lib/b/three.wav", 200, 8);
    try writeWav(fixture.tmp.dir, "lib/a-b/unseen.wav", 100, 9);

    const subtrees = try search.normalizeSubtrees(allocator, &.{ "b/sub", "a", "a/nested", "a" });
    defer allocator.free(subtrees);
    try std.testing.expectEqual(@as(usize, 2), subtrees.len);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .subtrees = subtrees });
    try std.testing.expect(try db.inspectFile("a/one.wav") == null);
    try std.testing.expect(try db.inspectFile("a/new.wav") != null);
    try std.testing.expect(try db.inspectFile("a/two.wav") != null);
    try std.testing.expectEqual(four.id, (try db.inspectFile("a/moved.wav")).?.id);
    try std.testing.expect(try db.inspectFile("b/sub/four.wav") == null);
    try std.testing.expectEqual(three.content_hash, (try db.inspectFile("b/three.wav")).?.content_hash);
    // "a-b/" sorts between "a/" bounds yet lies outside the "a" subtree.
    try std.testing.expectEqual(sibling.id, (try db.inspectFile("a-b/sibling.wav")).?.id);
    try std.testing.expect(try db.inspectFile("a-b/unseen.wav") == null);
    try std.testing.expect(try db.inspectFile("root.wav") != null);

    // The same directory rescanned later observes its edit.
    try search.indexFolderWithOptions(allocator, 1, root, .{ .subtrees = &.{"b"} });
    const edited = (try db.inspectFile("b/three.wav")).?;
    try std.testing.expectEqual(three.id, edited.id);
    try std.testing.expect(edited.content_hash != three.content_hash);

    // A deleted directory removes its files; a symlinked one is not followed,
    // matching a full walk, which does not descend into links.
    try fixture.tmp.dir.deleteTree(io, "lib/a");
    try fixture.tmp.dir.symLink(io, "b", "lib/link", .{ .is_directory = true });
    try search.indexFolderWithOptions(allocator, 1, root, .{ .subtrees = &.{ "a", "link" } });
    try std.testing.expect(try db.inspectFile("a/two.wav") == null);
    try std.testing.expect(try db.inspectFile("a/moved.wav") == null);
    try std.testing.expect(try db.inspectFile("link/three.wav") == null);
    try std.testing.expect(try db.inspectFile("b/three.wav") != null);
    // Another spelling of an indexed directory, which a case-insensitive
    // filesystem would open, must not stage duplicate rows under new bytes.
    try search.indexFolderWithOptions(allocator, 1, root, .{ .subtrees = &.{"B"} });
    try std.testing.expect(try db.inspectFile("B/three.wav") == null);
    try std.testing.expectEqual(edited.id, (try db.inspectFile("b/three.wav")).?.id);

    for ([_][]const u8{ "", "/a", "a/", "a/../b", "./a", "a//b", "a\\b", "C:a" }) |invalid| {
        try std.testing.expectError(error.InvalidSubtree, search.normalizeSubtrees(allocator, &.{invalid}));
    }
}

test "single-insert publication, subtree-scoped staging, and root-unchanged retention" {
    const sep = std.fs.path.sep_str;
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    // Inserting a new file with UCS category, description, and full identity
    // must fire files_ai once (generation +1), not follow-up UPDATE triggers.
    const gen_before = try rawScalar(fixture.db_path, "SELECT generation FROM catalog_stats WHERE singleton=1");
    try db.applyFolderIndex(1, &.{
        .{
            .path = "/lib" ++ sep ++ "a" ++ sep ++ "AIRBlow_wind.wav",
            .relative_path = "a/AIRBlow_wind.wav",
            .name = "AIRBlow_wind.wav",
            .search_text = "a air blow wind wav wind",
            .description = "soft wind blow",
            .duration_ms = 1000,
            .content_hash = 42,
            .identity_kind = .full,
            .hash_algorithm = .wyhash_size_le64_v1,
            .file_size = 1024,
            .mtime_ns = 100,
        },
        .{
            .path = "/lib" ++ sep ++ "b" ++ sep ++ "hit.wav",
            .relative_path = "b/hit.wav",
            .name = "hit.wav",
            .search_text = "b hit wav",
            .duration_ms = 500,
            .content_hash = 43,
            .identity_kind = .full,
            .hash_algorithm = .wyhash_size_le64_v1,
            .file_size = 512,
            .mtime_ns = 200,
        },
    });
    const gen_after = try rawScalar(fixture.db_path, "SELECT generation FROM catalog_stats WHERE singleton=1");
    try std.testing.expectEqual(gen_before + 2, gen_after);

    // Subtree-scoped staging copies only matching subtrees, and an empty new
    // subtree still records folder_has_rows=true so it won't trigger a full walk.
    var sub_a = try db.IndexStage.initForSubtrees(1, &.{"a"}, null);
    defer sub_a.deinit();
    try std.testing.expectEqual(@as(usize, 1), sub_a.old_count);
    try std.testing.expect(sub_a.folder_has_rows);

    var sub_new = try db.IndexStage.initForSubtrees(1, &.{"new_dir"}, null);
    defer sub_new.deinit();
    try std.testing.expectEqual(@as(usize, 0), sub_new.old_count);
    try std.testing.expect(sub_new.folder_has_rows);

    // Unchanged retention at the same root skips per-row path updates.
    try sub_a.retainUnchanged("a/AIRBlow_wind.wav");
    try sub_a.publishAtRoot("/lib", null);
    try std.testing.expectEqual(gen_after, try rawScalar(fixture.db_path, "SELECT generation FROM catalog_stats WHERE singleton=1"));

    // Moving the library root still updates retained rows' full paths.
    var moved = try db.IndexStage.init(1, null);
    defer moved.deinit();
    try moved.retainUnchanged("a/AIRBlow_wind.wav");
    try moved.retainUnchanged("b/hit.wav");
    try moved.publishAtRoot("/moved-lib", null);
    try std.testing.expect((try db.lookupFile(0, "/moved-lib" ++ sep ++ "a" ++ sep ++ "AIRBlow_wind.wav")) != null);
    try std.testing.expect((try db.lookupFile(0, "/moved-lib" ++ sep ++ "b" ++ sep ++ "hit.wav")) != null);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "subtree rescan checks whole-library move digest uniqueness (#52)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    try fixture.tmp.dir.createDirPath(io, "lib1/Doors");
    try fixture.tmp.dir.createDirPath(io, "lib1/Backup");
    try fixture.tmp.dir.createDirPath(io, "lib2/Other");
    try writeWav(fixture.tmp.dir, "lib1/Doors/slam.wav", 4000, 16000);
    try writeWav(fixture.tmp.dir, "lib1/Backup/slam.wav", 4000, 16000);
    try writeWav(fixture.tmp.dir, "lib1/Doors/unique.wav", 6000, 16000);
    // Identical bytes in an unrelated library must NOT block a unique rename in lib1.
    try writeWav(fixture.tmp.dir, "lib2/Other/unique.wav", 6000, 16000);

    const root1 = try std.fs.path.join(allocator, &.{ fixture.root, "lib1" });
    defer allocator.free(root1);
    const root2 = try std.fs.path.join(allocator, &.{ fixture.root, "lib2" });
    defer allocator.free(root2);

    try search.indexFolderWithOptions(allocator, 1, root1, .{});
    try search.indexFolderWithOptions(allocator, 2, root2, .{});

    const doors_slam = (try db.inspectFile("Doors/slam.wav")).?;
    const backup_slam = (try db.inspectFile("Backup/slam.wav")).?;
    const doors_uniq = (try db.inspectFile("Doors/unique.wav")).?;

    // Rename both files inside Doors/ and rescan only Doors/.
    try fixture.tmp.dir.rename("lib1/Doors/slam.wav", fixture.tmp.dir, "lib1/Doors/slam_moved.wav", io);
    try fixture.tmp.dir.rename("lib1/Doors/unique.wav", fixture.tmp.dir, "lib1/Doors/unique_moved.wav", io);
    try search.indexFolderWithOptions(allocator, 1, root1, .{ .subtrees = &.{"Doors"} });

    // Ambiguous duplicate (identical copy in unscanned Backup/) declines ID transfer.
    const moved_slam = (try db.inspectFile("Doors/slam_moved.wav")).?;
    try std.testing.expect(moved_slam.id != doors_slam.id);
    try std.testing.expectEqual(backup_slam.id, (try db.inspectFile("Backup/slam.wav")).?.id);
    try std.testing.expect(try db.inspectFile("Doors/slam.wav") == null);

    // Unique proof inside lib1 preserves ID even though lib2 has identical bytes.
    const moved_uniq = (try db.inspectFile("Doors/unique_moved.wav")).?;
    try std.testing.expectEqual(doors_uniq.id, moved_uniq.id);
    try std.testing.expect(try db.inspectFile("Doors/unique.wav") == null);

    // Copying a file while its original remains gets a fresh ID.
    try writeWav(fixture.tmp.dir, "lib1/Doors/unique_copy.wav", 6000, 16000);
    try search.indexFolderWithOptions(allocator, 1, root1, .{ .subtrees = &.{"Doors"} });
    const copied = (try db.inspectFile("Doors/unique_copy.wav")).?;
    try std.testing.expect(copied.id != moved_uniq.id);
    try std.testing.expectEqual(moved_uniq.id, (try db.inspectFile("Doors/unique_moved.wav")).?.id);
}

test "parallel scan pool pre-allocates job queue safely across many files (#33)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    try fixture.tmp.dir.createDirPath(io, "lib/pack");
    for (0..48) |i| {
        var name_buf: [64]u8 = undefined;
        const rel = try std.fmt.bufPrint(&name_buf, "lib/pack/sound_{d:0>3}.wav", .{i});
        try writeWav(fixture.tmp.dir, rel, @intCast(200 + i * 10), @intCast(i + 1));
    }
    const root = try std.fs.path.join(allocator, &.{ fixture.root, "lib" });
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .workers = 4 });
    try std.testing.expectEqual(@as(i32, 48), try db.countForFolder(1));
}

test "ws_file_path_v1 returns full paths over 1024 bytes without truncation (#39)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    try std.testing.expect((main_c.ws_capabilities() & abi_c.WS_CAP_LONG_PATHS) != 0);

    var long_path: std.ArrayList(u8) = .empty;
    defer long_path.deinit(allocator);
    try long_path.appendSlice(allocator, "/long-root");
    for (0..45) |_| try long_path.appendSlice(allocator, "/very_long_directory_segment");
    try long_path.appendSlice(allocator, "/sfx_clip.wav");
    try std.testing.expect(long_path.items.len > 1200);

    try db.applyFolderIndex(1, &.{.{
        .path = long_path.items,
        .relative_path = long_path.items[11..],
        .name = "sfx_clip.wav",
        .search_text = "sfx clip wav",
        .duration_ms = 500,
        .content_hash = 999,
        .identity_kind = .full,
        .hash_algorithm = .wyhash_size_le64_v1,
        .file_size = 512,
        .mtime_ns = 100,
    }});
    const row = (try db.inspectFile(long_path.items[11..])).?;

    const row_id: c_int = @intCast(row.id);

    var required: u64 = 0;
    // Size query returns -2 and reports exact byte length including NUL.
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_file_path_v1(row_id, null, 0, &required));
    try std.testing.expectEqual(@as(u64, long_path.items.len + 1), required);

    // Too-small buffer also returns -2 and leaves required populated.
    var small: [32]u8 = undefined;
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_file_path_v1(row_id, &small, small.len, &required));
    try std.testing.expectEqual(@as(u64, long_path.items.len + 1), required);

    // Exact buffer copies the full NUL-terminated UTF-8 path.
    const buf = try allocator.alloc(u8, @intCast(required));
    defer allocator.free(buf);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_file_path_v1(row_id, buf.ptr, buf.len, &required));
    try std.testing.expectEqualStrings(long_path.items, std.mem.sliceTo(buf, 0));

    // Missing ID returns 0 and sets required to 0.
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_file_path_v1(999_999, buf.ptr, buf.len, &required));
    try std.testing.expectEqual(@as(u64, 0), required);

    // Invalid arguments return -1.
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_file_path_v1(0, buf.ptr, buf.len, &required));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_file_path_v1(row_id, null, 16, &required));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_file_path_v1(row_id, buf.ptr, buf.len, null));
}

test "WSEngine opaque handle manages open/close lifecycle and exclusivity (#39)" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const db_z = try allocator.dupeSentinel(u8, fixture.db_path, 0);
    defer allocator.free(db_z);

    try std.testing.expect((main_c.ws_capabilities() & abi_c.WS_CAP_ENGINE_HANDLE) != 0);

    const e1 = main_c.ws_engine_create_v1() orelse return error.OutOfMemory;
    defer main_c.ws_engine_destroy_v1(e1);
    const e2 = main_c.ws_engine_create_v1() orelse return error.OutOfMemory;
    defer main_c.ws_engine_destroy_v1(e2);

    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_engine_open_v1(null, db_z.ptr));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_engine_open_v1(e1, null));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_engine_open_v1(e1, db_z.ptr));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_folder_count(1));

    // A second handle cannot steal the active ABI-1 catalog while e1 is open.
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_engine_open_v1(e2, db_z.ptr));
    try std.testing.expectEqualStrings("EngineAlreadyOpen", std.mem.span(main_c.ws_last_error_message()));

    // Closing e1 is idempotent and releases ownership so e2 can open.
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_engine_close_v1(e1));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_engine_close_v1(e1));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_engine_open_v1(e2, db_z.ptr));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_folder_count(1));

    // Null destroy is harmless.
    main_c.ws_engine_destroy_v1(null);
}

test "ws_refinement_schedule_* C API manages queue deferrals and fairness (#39)" {
    const sched = main_c.ws_refinement_schedule_create_v1() orelse return error.OutOfMemory;
    defer main_c.ws_refinement_schedule_destroy_v1(sched);
    const all = abi_c.WS_REFINEMENT_QUEUE_WAVEFORM | abi_c.WS_REFINEMENT_QUEUE_ACOUSTIC | abi_c.WS_REFINEMENT_QUEUE_SEMANTIC;
    try std.testing.expectEqual(@as(u32, abi_c.WS_REFINEMENT_QUEUE_WAVEFORM), main_c.ws_refinement_schedule_next_v1(sched, all, 1000));
    main_c.ws_refinement_schedule_defer_v1(sched, abi_c.WS_REFINEMENT_QUEUE_ACOUSTIC, 5000);
    try std.testing.expectEqual(@as(u32, abi_c.WS_REFINEMENT_QUEUE_ACOUSTIC), main_c.ws_refinement_schedule_deferred_mask_v1(sched, 2000));
    try std.testing.expectEqual(@as(u32, abi_c.WS_REFINEMENT_QUEUE_WAVEFORM), main_c.ws_refinement_schedule_next_v1(sched, all, 2000));
    try std.testing.expectEqual(@as(u32, abi_c.WS_REFINEMENT_QUEUE_SEMANTIC), main_c.ws_refinement_schedule_next_v1(sched, all, 2000));
    main_c.ws_refinement_schedule_reset_v1(sched, 0);
    try std.testing.expectEqual(@as(u32, 0), main_c.ws_refinement_schedule_deferred_mask_v1(sched, 2000));
    main_c.ws_refinement_schedule_destroy_v1(null);
}

test "OR splits plain words into bounded alternatives" {
    const two = search.parseSearchQuery("rain roof OR door creak >1s");
    try std.testing.expectEqual(@as(usize, 2), two.alternativeCount());
    try std.testing.expectEqualStrings("rain roof", two.alternative(0));
    try std.testing.expectEqualStrings("door creak", two.alternative(1));
    // Semantic text keeps every alternative's words, without the operator.
    try std.testing.expectEqualStrings("rain roof door creak", two.text.slice());
    const many = search.parseSearchQuery("a OR b OR c OR d OR e");
    try std.testing.expectEqual(@as(usize, 4), many.alternativeCount());
    try std.testing.expectEqualStrings("d e", many.alternative(3));
    try std.testing.expectEqual(@as(usize, 1), search.parseSearchQuery("rain or roof").alternativeCount());
}

test "quoted phrases, name: and path: constraints filter lexical and hybrid results" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const Spec = struct { path: []const u8, text: []const u8 };
    const specs = [_]Spec{
        .{ .path = "Foley/Doors/metal_door_slam.wav", .text = "foley doors metal door slam wav" },
        .{ .path = "Foley/Doors/door_creak.wav", .text = "foley doors door creak wav" },
        .{ .path = "Ambience/Rain/door_rain.wav", .text = "ambience rain door rain wav" },
        .{ .path = "Ambience/Rain/rain_roof.wav", .text = "ambience rain rain roof wav" },
        .{ .path = "Ambience/Rain/rain_window.wav", .text = "ambience rain rain window wav" },
        .{ .path = "Misc/opaque_take_07.wav", .text = "misc opaque take 07 wav" },
    };
    var files: [specs.len]db.ScannedFile = undefined;
    var path_bufs: [specs.len][96]u8 = undefined;
    for (specs, 0..) |spec, i| files[i] = .{
        .path = std.fmt.bufPrint(&path_bufs[i], "/lib/{s}", .{spec.path}) catch unreachable,
        .relative_path = spec.path,
        .name = std.fs.path.basename(spec.path),
        .search_text = spec.text,
        .duration_ms = 1000,
        .content_hash = @intCast(i + 1),
        .file_size = 100,
        .mtime_ns = 100,
    };
    try db.applyFolderIndex(1, &files);

    var rows: [8]main_c.WSResult = undefined;
    const Case = struct { query: []const u8, names: []const []const u8 };
    for ([_]Case{
        .{ .query = "\"metal door\"", .names = &.{"metal_door_slam.wav"} },
        .{ .query = "\"door metal\"", .names = &.{} },
        .{ .query = "door path:foley", .names = &.{ "door_creak.wav", "metal_door_slam.wav" } },
        .{ .query = "name:creak", .names = &.{"door_creak.wav"} },
        .{ .query = "name:\"door slam\"", .names = &.{"metal_door_slam.wav"} },
        .{ .query = "door -creak path:doors", .names = &.{"metal_door_slam.wav"} },
        .{ .query = ">0.5s path:rain name:roof", .names = &.{"rain_roof.wav"} },
        .{ .query = "creak OR roof", .names = &.{ "door_creak.wav", "rain_roof.wav" } },
        .{ .query = "OR metal door OR window OR", .names = &.{ "metal_door_slam.wav", "rain_window.wav" } },
        // Filters, exclusions and field constraints apply to every alternative.
        .{ .query = "creak OR roof path:rain", .names = &.{"rain_roof.wav"} },
        .{ .query = "slam OR window -metal", .names = &.{"rain_window.wav"} },
    }) |case| {
        const count = try search.search(allocator, case.query, 1, &rows, rows.len);
        try std.testing.expectEqual(case.names.len, count);
        for (case.names) |name| {
            const found = for (rows[0..count]) |row| {
                if (std.mem.eql(u8, std.mem.sliceTo(&row.name, 0), name)) break true;
            } else false;
            try std.testing.expect(found);
        }
    }

    // Hybrid results honor the same constraints.
    _ = try db.embeddings.setSemanticModel("test/requirements", 2);
    const creak = (try db.inspectFile("Foley/Doors/door_creak.wav")).?;
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(creak.id), creak.content_hash, &.{ 1, 0 });
    try std.testing.expectEqual(@as(usize, 1), try search.searchWithEmbedding(allocator, "door name:slam", &.{ 1, 0 }, 1, &rows, rows.len));
    try std.testing.expectEqualStrings("metal_door_slam.wav", std.mem.sliceTo(&rows[0].name, 0));
    // Hybrid fusion keeps each alternative's lexical rows beside semantic hits.
    const fused = try search.searchWithEmbedding(allocator, "slam OR window", &.{ 1, 0 }, 1, &rows, rows.len);
    try std.testing.expectEqual(@as(usize, 3), fused);
    for ([_][]const u8{ "metal_door_slam.wav", "rain_window.wav", "door_creak.wav" }) |name| {
        const found = for (rows[0..fused]) |row| {
            if (std.mem.eql(u8, std.mem.sliceTo(&row.name, 0), name)) break true;
        } else false;
        try std.testing.expect(found);
    }
}

test "confident semantic matches compete with folder-path lexical matches" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const Spec = struct { path: []const u8, text: []const u8 };
    // Every Ambience file matches "ambience" only through its folder (tier 2).
    const specs = [_]Spec{
        .{ .path = "Ambience/rain_roof.wav", .text = "ambience rain roof wav" },
        .{ .path = "Ambience/rain_window.wav", .text = "ambience rain window wav" },
        .{ .path = "Ambience/wind_trees.wav", .text = "ambience wind trees wav" },
        .{ .path = "Misc/opaque_take_07.wav", .text = "misc opaque take 07 wav" },
    };
    var files: [specs.len]db.ScannedFile = undefined;
    var path_bufs: [specs.len][96]u8 = undefined;
    for (specs, 0..) |spec, i| files[i] = .{
        .path = std.fmt.bufPrint(&path_bufs[i], "/lib/{s}", .{spec.path}) catch unreachable,
        .relative_path = spec.path,
        .name = std.fs.path.basename(spec.path),
        .search_text = spec.text,
        .duration_ms = 1000,
        .content_hash = @intCast(i + 1),
        .file_size = 100,
        .mtime_ns = 100,
    };
    try db.applyFolderIndex(1, &files);
    _ = try db.embeddings.setSemanticModel("test/blend", 2);
    const opaque_file = (try db.inspectFile("Misc/opaque_take_07.wav")).?;
    var rows: [8]main_c.WSResult = undefined;

    // Cosine 1.0: ranks right after the top lexical hit, ahead of weaker ones.
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(opaque_file.id), opaque_file.content_hash, &.{ 1, 0 });
    try std.testing.expectEqual(@as(usize, 4), try search.searchWithEmbedding(allocator, "ambience", &.{ 1, 0 }, 1, &rows, rows.len));
    try std.testing.expectEqualStrings("opaque_take_07.wav", std.mem.sliceTo(&rows[1].name, 0));

    // Cosine 0.3 is partial confidence: it stays below every lexical match.
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(opaque_file.id), opaque_file.content_hash, &.{ 0.3, 0.9539392 });
    try std.testing.expectEqual(@as(usize, 4), try search.searchWithEmbedding(allocator, "ambience", &.{ 1, 0 }, 1, &rows, rows.len));
    try std.testing.expectEqualStrings("opaque_take_07.wav", std.mem.sliceTo(&rows[3].name, 0));
}

test "lexical reader runs without write mutex, hydrates >64 hits in batches, and supports -term exclusions" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    var files: [72]db.ScannedFile = undefined;
    var path_bufs: [72][64]u8 = undefined;
    var name_bufs: [72][32]u8 = undefined;
    var text_bufs: [72][64]u8 = undefined;
    for (0..files.len) |i| {
        const suffix = if (i % 2 == 0) "loop" else "oneshot";
        const name = std.fmt.bufPrint(&name_bufs[i], "rain_{s}_{d:0>2}.wav", .{ suffix, i }) catch unreachable;
        const path = std.fmt.bufPrint(&path_bufs[i], "/lib/{s}", .{name}) catch unreachable;
        const text = std.fmt.bufPrint(&text_bufs[i], "rain {s} {d:0>2}", .{ suffix, i }) catch unreachable;
        files[i] = .{
            .path = path,
            .relative_path = name,
            .name = name,
            .search_text = text,
            .duration_ms = 1000,
            .content_hash = @intCast(i + 1),
            .file_size = 100,
            .mtime_ns = 100,
        };
    }
    try db.applyFolderIndex(1, &files);

    // Batched hydration across >64 hits returns all 72 files.
    var rows: [80]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 72), try search.search(allocator, "rain", 1, &rows, rows.len));

    // -term exclusion filters out matching tokens in lexical, duration, and hybrid searches.
    try std.testing.expectEqual(@as(usize, 36), try search.search(allocator, "rain -loop", 1, &rows, rows.len));
    for (rows[0..36]) |row| {
        try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&row.name, 0), "loop") == null);
    }
    try std.testing.expectEqual(@as(usize, 36), try search.search(allocator, ">0.5s -loop", 1, &rows, rows.len));

    // Semantic channel also honors -term exclusions.
    _ = try db.embeddings.setSemanticModel("test/excl", 2);
    const loop_file = (try db.inspectFile("rain_loop_00.wav")).?;
    const shot_file = (try db.inspectFile("rain_oneshot_01.wav")).?;
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(loop_file.id), loop_file.content_hash, &.{ 1, 0 });
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(shot_file.id), shot_file.content_hash, &.{ 1, 0 });
    try std.testing.expectEqual(@as(usize, 36), try search.searchWithEmbedding(allocator, "rain -loop", &.{ 1, 0 }, 1, &rows, rows.len));
    for (rows[0..36]) |row| {
        try std.testing.expect(std.mem.indexOf(u8, std.mem.sliceTo(&row.name, 0), "loop") == null);
    }

    // Lexical queries use the dedicated read-only WAL connection and do not
    // deadlock when the primary write connection mutex is held.
    db.lock();
    defer db.mutex.unlock();
    const hits = try db.unicodeCandidates(allocator, "\"rain\"*", .{ .folder_id = 1 }, 10);
    defer allocator.free(hits);
    try std.testing.expectEqual(@as(usize, 10), hits.len);
}

test "exclusions, phrases, and field constraints apply before limits and beyond 2048-byte text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);

    var files: std.ArrayList(db.ScannedFile) = .empty;
    defer {
        for (files.items) |f| {
            allocator.free(f.path);
            allocator.free(f.relative_path);
            allocator.free(f.name);
            allocator.free(f.search_text);
        }
        files.deinit(allocator);
    }

    // 270 alphabetically early <2s rain loop files (exceeding MAX_CANDIDATES=256).
    for (0..270) |i| {
        const name = try std.fmt.allocPrint(allocator, "aa_rain_loop_{d:0>3}.wav", .{i});
        const path = try std.fmt.allocPrint(allocator, "/lib/loops/{s}", .{name});
        const rel = try std.fmt.allocPrint(allocator, "loops/{s}", .{name});
        const stext = try std.fmt.allocPrint(allocator, "rain rain loop {d:0>3}", .{i});
        try files.append(allocator, .{
            .path = path,
            .relative_path = rel,
            .name = name,
            .search_text = stext,
            .duration_ms = 1000,
            .content_hash = @intCast(i + 1),
            .file_size = 100,
            .mtime_ns = 1,
        });
    }
    // Qualifying file #271: alphabetically late, lower BM25, plus long >2048-byte metadata.
    var long_text: std.ArrayList(u8) = .empty;
    defer long_text.deinit(allocator);
    try long_text.appendSlice(allocator, "foley rain ");
    for (0..300) |_| try long_text.appendSlice(allocator, "padding ");
    try long_text.appendSlice(allocator, "deep cavern echo");
    try files.append(allocator, .{
        .path = try allocator.dupe(u8, "/lib/foley/zz_target.wav"),
        .relative_path = try allocator.dupe(u8, "foley/zz_target.wav"),
        .name = try allocator.dupe(u8, "zz_target.wav"),
        .search_text = try long_text.toOwnedSlice(allocator),
        .duration_ms = 1000,
        .content_hash = 9001,
        .file_size = 100,
        .mtime_ns = 1,
    });
    // Excluded word placed beyond the 2048-byte boundary.
    var long_excluded: std.ArrayList(u8) = .empty;
    defer long_excluded.deinit(allocator);
    try long_excluded.appendSlice(allocator, "foley rain ");
    for (0..300) |_| try long_excluded.appendSlice(allocator, "padding ");
    try long_excluded.appendSlice(allocator, "deep cavern forbidden");
    try files.append(allocator, .{
        .path = try allocator.dupe(u8, "/lib/foley/zz_forbidden.wav"),
        .relative_path = try allocator.dupe(u8, "foley/zz_forbidden.wav"),
        .name = try allocator.dupe(u8, "zz_forbidden.wav"),
        .search_text = try long_excluded.toOwnedSlice(allocator),
        .duration_ms = 1000,
        .content_hash = 9002,
        .file_size = 100,
        .mtime_ns = 1,
    });
    try db.applyFolderIndex(1, files.items);

    var rows: [8]main_c.WSResult = undefined;
    // Filter-only: <2s -loop must skip all 270 early loops and find both zz_ files.
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "<2s -loop", 1, &rows, rows.len));
    // Lexical: rain -loop -forbidden must skip 270 loops AND reject zz_forbidden (>2048B).
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "rain -loop -forbidden", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("zz_target.wav", std.mem.sliceTo(&rows[0].name, 0));
    // Quoted phrase beyond 2048 bytes + path: constraint.
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "\"deep cavern\" path:foley -forbidden", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("zz_target.wav", std.mem.sliceTo(&rows[0].name, 0));

    // Semantic top-K: 270 loops have closer vectors [1, 0], zz_target has [0.8, 0.6].
    _ = try db.embeddings.setSemanticModel("test/pre-limit", 2);
    for (0..270) |i| {
        const rel = try std.fmt.allocPrint(allocator, "loops/aa_rain_loop_{d:0>3}.wav", .{i});
        defer allocator.free(rel);
        const info = (try db.inspectFile(rel)).?;
        try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(info.id), info.content_hash, &.{ 1, 0 });
    }
    const target_info = (try db.inspectFile("foley/zz_target.wav")).?;
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(target_info.id), target_info.content_hash, &.{ 0.8, 0.6 });
    const count = try search.searchWithEmbedding(allocator, "storm name:zz_target -loop", &.{ 1, 0 }, 1, &rows, rows.len);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("zz_target.wav", std.mem.sliceTo(&rows[0].name, 0));
}

test "Unicode folding, trigrams, and typo matching align with FTS5 across accents and non-Latin terms" {
    const text_mod = @import("text.zig");
    // Accented upper/lowercase, composed vs decomposed, ñ/Ñ -> n, and CJK.
    try std.testing.expectEqualStrings("explosion", text_mod.normalize("EXPLOSIÓN").slice());
    try std.testing.expectEqualStrings("explosion", text_mod.normalize("explosio\u{0301}n").slice());
    try std.testing.expectEqualStrings("pajaro", text_mod.normalize("PÁJARO").slice());
    try std.testing.expectEqualStrings("nino", text_mod.normalize("NIÑO").slice());
    try std.testing.expect(text_mod.containsNormalizedPhrase("GRAN EXPLOSIÓN metálica", "explosion metalica"));
    try std.testing.expect(text_mod.containsNormalizedPhrase("café 東京", "東京"));
    // Multibyte substitution edit distance counts codepoints, not bytes.
    try std.testing.expect(text_mod.distanceAtMostOne("pájaro", "pájero"));
    try std.testing.expect(text_mod.distanceAtMostOne("東京駅", "東京港"));
    try std.testing.expect(!text_mod.distanceAtMostOne("pájaro", "pajxxo"));
    // Trigram expressions slice complete UTF-8 characters and stay valid UTF-8.
    const tri = search.buildTrigramQuery("東京駅前 café explosión");
    try std.testing.expect(std.unicode.utf8ValidateSlice(tri.slice()));
    try std.testing.expect(std.mem.indexOf(u8, tri.slice(), "\"東京駅\"") != null);

    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/es/EXPLOSIÓN_metal.wav", .relative_path = "EXPLOSIÓN_metal.wav", .name = "EXPLOSIÓN_metal.wav", .search_text = "EXPLOSIÓN metal fuerte pájaro niño 東京駅", .duration_ms = 500, .content_hash = 1, .file_size = 10, .mtime_ns = 1 },
        .{ .path = "/es/agua_calma.wav", .relative_path = "agua_calma.wav", .name = "agua_calma.wav", .search_text = "agua calma lluvia", .duration_ms = 500, .content_hash = 2, .file_size = 10, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, &files);
    var rows: [4]main_c.WSResult = undefined;
    // Quoted phrase, field-scoped name:, exclusion, ñ/n, and non-Latin queries.
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "\"explosión metal\"", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "name:explosión", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "\"niño\"", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "\"nino\"", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "\"東京駅\"", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "metal -explosión", 1, &rows, rows.len));
    // Short typo on accented Spanish word (pajero -> pajaro).
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "pájero", 1, &rows, rows.len));
}

test "soft proximity and natural-language duration intent rank within match tiers without overriding exact hits" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/lib/a_scattered.wav", .relative_path = "a_scattered.wav", .name = "a_scattered.wav", .search_text = "heavy library archive room studio wood door wooden floor metal slam", .duration_ms = 1200, .content_hash = 1, .file_size = 10, .mtime_ns = 1 },
        .{ .path = "/lib/z_contiguous.wav", .relative_path = "z_contiguous.wav", .name = "z_contiguous.wav", .search_text = "recording of a heavy door slam in hallway", .duration_ms = 1200, .content_hash = 2, .file_size = 10, .mtime_ns = 1 },
        .{ .path = "/lib/a_long_click.wav", .relative_path = "a_long_click.wav", .name = "a_long_click.wav", .search_text = "short metal click ambience bed", .duration_ms = 15_000, .content_hash = 3, .file_size = 10, .mtime_ns = 1 },
        .{ .path = "/lib/z_short_click.wav", .relative_path = "z_short_click.wav", .name = "z_short_click.wav", .search_text = "short metal click crisp", .duration_ms = 400, .content_hash = 4, .file_size = 10, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, &files);
    var rows: [4]main_c.WSResult = undefined;

    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "heavy door slam", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("z_contiguous.wav", std.mem.sliceTo(&rows[0].name, 0));

    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "short metal click", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("z_short_click.wav", std.mem.sliceTo(&rows[0].name, 0));
}
