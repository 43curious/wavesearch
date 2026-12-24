//! Disposable production-path benchmarks; PATH must not already exist.
const std = @import("std");
const db = @import("db.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const clap_audio = @import("clap_audio.zig");
const fingerprint = @import("fingerprint.zig");
const perf = @import("perf.zig");
const relevance = @import("relevance.zig");
const allocator = std.heap.c_allocator;
const runs = 30;

pub fn main(init: std.process.Init) !void {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const mode = args.next() orelse return error.MissingMode;
    const path = args.next() orelse return error.MissingPath;
    const count = try std.fmt.parseInt(usize, args.next() orelse "10000", 10);
    // Only `scan` reads the optional worker count.
    const workers = try std.fmt.parseInt(u8, args.next() orelse "1", 10);
    if (args.next() != null or count == 0 or count > std.math.maxInt(i32) or workers == 0) return error.InvalidArguments;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    file.close(io);
    defer {
        std.Io.Dir.cwd().deleteFile(io, path) catch {};
        for ([_][]const u8{ "-wal", "-shm" }) |suffix| {
            const sidecar = std.fmt.allocPrint(allocator, "{s}{s}", .{ path, suffix }) catch continue;
            defer allocator.free(sidecar);
            std.Io.Dir.cwd().deleteFile(io, sidecar) catch {};
        }
    }
    try db.open(allocator, path);
    defer db.close();
    if (std.mem.eql(u8, mode, "lexical-quality") or std.mem.eql(u8, mode, "lexical-name-weight")) {
        if (std.mem.eql(u8, mode, "lexical-name-weight")) {
            const zpath = try allocator.dupeSentinel(u8, path, 0);
            defer allocator.free(zpath);
            var h: ?*db.c.sqlite3 = null;
            if (db.c.sqlite3_open(zpath, &h) != db.c.SQLITE_OK) return error.OpenFailed;
            defer _ = db.c.sqlite3_close(h);
            // Disposable experiment only: description retains its production weight.
            if (db.c.sqlite3_exec(h, "INSERT INTO files_fts(files_fts,rank) VALUES('rank','bm25(1.0,4.0,2.0)')", null, null, null) != db.c.SQLITE_OK) return error.StepFailed;
        }
        _ = try lexicalQualityBench();
        return;
    }
    if (std.mem.eql(u8, mode, "fingerprint")) return fingerprintBench(io, count);
    if (std.mem.eql(u8, mode, "fingerprint-codec")) return fingerprintCodecBench(io, count);
    if (std.mem.eql(u8, mode, "trigram-detail")) return trigramDetailBench(path, count);
    if (std.mem.eql(u8, mode, "fingerprint-file")) return fingerprintFileBench(io, path, count);
    if (std.mem.eql(u8, mode, "clap-windows")) return clapWindowsBench(io, path, count);
    if (std.mem.eql(u8, mode, "acoustic-corpus")) return acousticCorpusBench(io, path, count);
    if (std.mem.eql(u8, mode, "metadata-scan")) return metadataScanBench(io, path, count);
    if (std.mem.eql(u8, mode, "scan")) return scanBench(io, path, count, workers);
    if (std.mem.eql(u8, mode, "stage")) return stageBench(io, path, count);
    if (std.mem.eql(u8, mode, "index-contention")) return indexContentionBench(io, count);
    if (std.mem.eql(u8, mode, "quality")) {
        const score = try qualityBench(io);
        if (score < 0.95) return error.QualityRegression;
        return;
    }
    try db.insertSyntheticBenchmarkFiles(count);
    if (std.mem.eql(u8, mode, "catalog")) return catalogBench(io);
    if (std.mem.eql(u8, mode, "waveform")) return waveformBench(io, count);
    if (std.mem.eql(u8, mode, "acoustic")) return acousticBench(io, count);
    return error.InvalidMode;
}

fn catalogBench(io: std.Io) !void {
    const output = try allocator.alloc(main_c.WSResult, 100);
    defer allocator.free(output);
    var exact: [runs]u64 = undefined;
    var typo: [runs]u64 = undefined;
    var staged: [runs]u64 = undefined;
    for (0..runs) |i| {
        var start = std.Io.Clock.awake.now(io);
        const n = try search.search(allocator, "impact-00000000.wav", null, output.ptr, output.len);
        if (n == 0 or output[0].file_id != 1) return error.ExactNameRegression;
        exact[i] = elapsed(io, start);
        start = std.Io.Clock.awake.now(io);
        if (try search.search(allocator, "impaxt", null, output.ptr, output.len) == 0) return error.TypoRegression;
        typo[i] = elapsed(io, start);
        const request = main_c.ws_query_create() orelse return error.OutOfMemory;
        defer main_c.ws_query_destroy(request);
        start = std.Io.Clock.awake.now(io);
        if (main_c.ws_search_v2(request, "impaxt", -1, output.ptr, @intCast(output.len), 1) <= 0 or
            main_c.ws_search_v2(request, "impaxt", -1, output.ptr, @intCast(output.len), 0) <= 0) return error.StagedSearchRegression;
        staged[i] = elapsed(io, start);
    }
    report("exact_name", &exact);
    report("typo", &typo);
    report("lexical_then_hybrid_without_provider", &staged);
    std.debug.print("peak_rss_bytes={d}\n", .{perf.peakRssBytes()});
}

// Measures metadata reads while the real staging and atomic publication paths
// run on another thread. The corpus stays in the disposable benchmark database.
fn indexContentionBench(io: std.Io, count: usize) !void {
    const rows = try allocator.alloc(db.ScannedFile, count);
    defer allocator.free(rows);
    var initialized: usize = 0;
    defer for (rows[0..initialized]) |row| allocator.free(row.path);
    for (rows, 0..) |*row, i| {
        const path = try std.fmt.allocPrint(allocator, "impact-{d:0>8}.wav", .{i});
        row.* = .{ .path = path, .relative_path = path, .name = path, .search_text = "impact original", .duration_ms = 10, .content_hash = 1, .file_size = 1, .mtime_ns = 1 };
        initialized += 1;
    }
    try db.applyFolderIndex(1, rows);
    const State = struct {
        done: std.atomic.Value(bool) = .init(false),
        stage: ?db.IndexStage = null,
        err: ?anyerror = null,
        publish: bool = false,
        fn run(self: *@This()) void {
            defer self.done.store(true, .release);
            if (self.publish) {
                self.stage.?.publish(null) catch |err| {
                    self.err = err;
                };
            } else {
                self.stage = db.IndexStage.init(1, null) catch |err| {
                    self.err = err;
                    return;
                };
            }
        }
    };
    var state = State{};
    defer if (state.stage) |*stage| stage.deinit();
    for ([_][]const u8{ "manifest", "publication" }, 0..) |phase, index| {
        if (index == 1) {
            for (rows) |*row| {
                row.mtime_ns = 2;
                row.content_hash = 2;
                row.search_text = "impact updated";
                try state.stage.?.append(row.*);
            }
            state.publish = true;
            state.done.store(false, .release);
        }
        const start = std.Io.Clock.awake.now(io);
        const worker = try std.Thread.spawn(.{}, State.run, .{&state});
        var worst: u64 = 0;
        var queries: usize = 0;
        var results: [10]main_c.WSResult = undefined;
        while (!state.done.load(.acquire)) {
            const query_start = std.Io.Clock.awake.now(io);
            const found = search.search(allocator, "impact-00000000.wav", null, &results, results.len) catch |err| {
                worker.join();
                return err;
            };
            if (found != 1) {
                worker.join();
                return error.ConcurrentSearchRegression;
            }
            worst = @max(worst, elapsed(io, query_start));
            queries += 1;
        }
        worker.join();
        if (state.err) |err| return err;
        std.debug.print("{s}_ms={d:.3} concurrent_queries={d} worst_query_ms={d:.3}\n", .{ phase, perf.milliseconds(elapsed(io, start)), queries, perf.milliseconds(worst) });
    }
    std.debug.print("index_count={d} peak_rss_bytes={d}\n", .{ count, perf.peakRssBytes() });
}

fn waveformBench(io: std.Io, count: usize) !void {
    const universal: [1024]u8 = @splat(1);
    const start = std.Io.Clock.awake.now(io);
    for (0..count) |row| {
        try db.waveforms.storeWaveformTiers(@intCast(row + 1), @intCast(row + 1), @intCast(1000 + row % 1_000_000), @intCast(row), 3, &universal, null);
    }
    std.debug.print("universal_store_count={d} total_ms={d:.3}\n", .{ count, perf.milliseconds(elapsed(io, start)) });
    var status_times: [runs]u64 = undefined;
    for (&status_times) |*time| {
        const t = std.Io.Clock.awake.now(io);
        const status = try db.waveforms.waveformCacheStatus();
        if (status.universal_count != count or status.universal_bytes != count * universal.len or status.pending_count != 0) return error.CounterRegression;
        time.* = elapsed(io, t);
    }
    report("waveform_status", &status_times);
    std.debug.print("peak_rss_bytes={d}\n", .{perf.peakRssBytes()});
}

fn acousticBench(io: std.Io, count: usize) !void {
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    var query: [fingerprint.SELECTOR_COUNT]u32 = undefined;
    for (&query, 0..) |*hash, i| hash.* = @intCast(0x081010 + i * 0x020202);
    var blob: [8]u8 = undefined;
    std.mem.writeInt(u32, blob[4..8], 0, .little);
    for (0..count) |row| {
        const hash = query[row % query.len];
        std.mem.writeInt(u32, blob[0..4], hash, .little);
        try db.fingerprints.upsertFingerprint(algorithm, @intCast(row + 1), @intCast(row + 1), &blob, &.{hash});
    }
    var times: [runs]u64 = undefined;
    for (&times) |*time| {
        const start = std.Io.Clock.awake.now(io);
        const ids = if (comptime @hasDecl(db, "fingerprintCandidateIdsWithStats")) bounded: {
            var stats = db.fingerprints.FingerprintCandidateStats{};
            const found = try db.fingerprints.fingerprintCandidateIdsWithStats(allocator, algorithm, &query, null, 128, &stats);
            if (stats.postings_read > db.fingerprints.FINGERPRINT_POSTING_BUDGET or stats.peak_candidates > db.fingerprints.FINGERPRINT_CANDIDATE_BUDGET) return error.BudgetRegression;
            if (time == &times[0]) std.debug.print("postings_read={d} peak_candidates={d} capped={}\n", .{ stats.postings_read, stats.peak_candidates, stats.capped });
            break :bounded found;
        } else try db.fingerprints.fingerprintCandidateIds(allocator, algorithm, &query, null, 128);
        defer allocator.free(ids);
        if (ids.len == 0) return error.AcousticRegression;
        time.* = elapsed(io, start);
    }
    report("acoustic_candidates", &times);
    std.debug.print("peak_rss_bytes={d}\n", .{perf.peakRssBytes()});
}

/// Real fingerprints at library scale. The caller supplies PATH.audio, a folder
/// of WAVs this mode only reads. Each catalog file is one clip mixed with
/// another at its own offset, so files share landmarks the way takes and
/// layered effects do; every tenth is a trimmed copy of the file before it.
/// Reports publication (candidates, exact comparison, edges) as the catalog
/// grows, find-similar latency, and a digest of every edge and ranking.
fn acousticCorpusBench(io: std.Io, path: []const u8, count: usize) !void {
    const acoustic = @import("acoustic.zig");
    const directory = try std.fmt.allocPrint(allocator, "{s}.audio", .{path});
    defer allocator.free(directory);
    var names: std.ArrayList([]u8) = .empty;
    var dir = try std.Io.Dir.cwd().openDir(io, directory, .{ .iterate = true });
    defer dir.close(io);
    var walker = dir.iterate();
    while (try walker.next(io)) |entry| if (std.ascii.endsWithIgnoreCase(entry.name, ".wav")) {
        try names.append(allocator, try std.fs.path.join(allocator, &.{ directory, entry.name }));
    };
    std.mem.sort([]u8, names.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    const clips = try allocator.alloc([]f32, names.items.len);
    if (clips.len < 2) return error.MissingAudio;
    for (names.items, clips) |name, *clip| {
        var reader = try @import("clap_audio.zig").CoreSharedDecoder.initFingerprint(allocator, io, name);
        defer reader.deinit();
        var samples: std.ArrayList(f32) = .empty;
        var buffer: [4096]f32 = undefined;
        while (true) {
            const n = try reader.nextFingerprint(&buffer);
            if (n == 0) break;
            try samples.appendSlice(allocator, buffer[0..n]);
        }
        clip.* = try samples.toOwnedSlice(allocator);
    }
    try db.insertSyntheticBenchmarkFiles(count);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    var digest = std.hash.Wyhash.init(0);
    var extraction: u64 = 0;
    var publication: u64 = 0;
    var mixed: []f32 = &.{};
    var published: usize = 0;
    for (0..count) |row| {
        const duplicate = row % 10 == 9;
        const base = if (duplicate) row - 1 else row;
        const a = clips[base % clips.len];
        const b = clips[(base / clips.len * 7 + base + 1) % clips.len];
        const shift = (base * 7919) % b.len;
        const length = if (duplicate) a.len * 4 / 5 else a.len;
        mixed = try allocator.realloc(mixed, length);
        for (mixed, 0..) |*sample, i| sample.* = a[i] + 0.7 * b[(i + shift) % b.len];
        var start = std.Io.Clock.awake.now(io);
        const landmarks = fingerprint.fromSamples(allocator, mixed) catch |err| switch (err) {
            error.InsufficientFingerprintDetail => continue,
            else => return err,
        };
        defer allocator.free(landmarks);
        extraction += elapsed(io, start);
        start = std.Io.Clock.awake.now(io);
        const id: i32 = @intCast(row + 1);
        if (!try acoustic.publishLandmarks(allocator, algorithm, id, id, landmarks, null, .{ .generation = @import("cancellation.zig").currentGeneration() })) return error.AcousticRegression;
        publication += elapsed(io, start);
        published += 1;
        if ((row + 1) % @max(1, count / 5) == 0) {
            std.debug.print("files={d} extraction_ms_per_file={d:.3} publish_ms_per_file={d:.3}\n", .{ row + 1, perf.milliseconds(extraction) / @as(f64, @floatFromInt(published)), perf.milliseconds(publication) / @as(f64, @floatFromInt(published)) });
            extraction = 0;
            publication = 0;
            published = 0;
        }
    }
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm);
    var times: [runs]u64 = undefined;
    for (&times, 0..) |*time, i| {
        const start = std.Io.Clock.awake.now(io);
        const results = (try acoustic.searchByFileId(allocator, @intCast(1 + i * (count - 1) / runs), null, 100)) orelse continue;
        time.* = elapsed(io, start);
        for (results) |result| digest.update(std.mem.asBytes(&[_]i64{ result.candidate.file_id, result.fingerprint_score_ppm, result.fingerprint_votes, result.offset_frames, result.group_id }));
    }
    report("find_similar", &times);
    std.debug.print("ranking_digest={x} peak_rss_bytes={d}\n", .{ digest.final(), perf.peakRssBytes() });
}

fn fingerprintBench(io: std.Io, seconds: usize) !void {
    const samples = try allocator.alloc(f32, try std.math.mul(usize, seconds, 16000));
    defer allocator.free(samples);
    var random = std.Random.DefaultPrng.init(42);
    for (samples) |*sample| sample.* = random.random().float(f32) * 2 - 1;
    var times: [runs]u64 = undefined;
    var hash: u64 = 0;
    var landmarks_count: usize = 0;
    for (&times) |*time| {
        const start = std.Io.Clock.awake.now(io);
        const landmarks = try fingerprint.fromSamples(allocator, samples);
        defer allocator.free(landmarks);
        time.* = elapsed(io, start);
        const blob = try fingerprint.serialize(allocator, landmarks);
        defer allocator.free(blob);
        const digest = std.hash.Wyhash.hash(0, blob);
        if (hash != 0 and hash != digest) return error.FingerprintChanged;
        hash = digest;
        landmarks_count = landmarks.len;
    }
    report("fingerprint", &times);
    std.debug.print("seconds={d} landmarks={d} storage_digest={x} peak_rss_bytes={d}\n", .{ seconds, landmarks_count, hash, perf.peakRssBytes() });
}

// The caller supplies PATH.wav; this mode never modifies or deletes that source.
fn fingerprintFileBench(io: std.Io, path: []const u8, seconds: usize) !void {
    if (seconds > 300) return error.InvalidArguments;
    const source = try std.fmt.allocPrint(allocator, "{s}.wav", .{path});
    defer allocator.free(source);
    var reads: u64 = 0;
    @import("audio_file.zig").bytes_read = &reads;
    defer @import("audio_file.zig").bytes_read = null;
    const start = std.Io.Clock.awake.now(io);
    const landmarks = try fingerprint.fromFile(allocator, io, source);
    defer allocator.free(landmarks);
    const elapsed_ns = elapsed(io, start);
    const blob = try fingerprint.serialize(allocator, landmarks);
    defer allocator.free(blob);
    var digest = std.hash.Wyhash.init(0);
    for (landmarks) |landmark| {
        var raw: [8]u8 = undefined;
        std.mem.writeInt(u32, raw[0..4], landmark.hash, .little);
        std.mem.writeInt(u32, raw[4..8], landmark.frame, .little);
        digest.update(&raw);
    }
    std.debug.print("fixture_seconds={d} source_read_bytes={d} extraction_ms={d:.3} landmarks={d} landmark_digest={x} blob_bytes={d} peak_rss_bytes={d}\n", .{ seconds, reads, @as(f64, @floatFromInt(elapsed_ns)) / 1e6, landmarks.len, digest.final(), blob.len, perf.peakRssBytes() });
}

// Caller-owned PATH.wav; renders its CLAP input windows COUNT times without
// a model, so preprocessing cost and output identity can be compared.
fn clapWindowsBench(io: std.Io, path: []const u8, repeats: usize) !void {
    const source = try std.fmt.allocPrint(allocator, "{s}.wav", .{path});
    defer allocator.free(source);
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, source, allocator);
    defer allocator.free(absolute);
    const window = try allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
    defer allocator.free(window);
    var digest = std.hash.Wyhash.init(0);
    var windows: usize = 0;
    const start = std.Io.Clock.awake.now(io);
    for (0..repeats) |_| {
        var reader = try clap_audio.WindowReader.initFile(allocator, io, absolute);
        defer reader.deinit();
        while (try reader.next(window)) {
            digest.update(std.mem.sliceAsBytes(window));
            windows += 1;
        }
    }
    std.debug.print("repeats={d} windows={d} preprocessing_ms={d:.3} window_digest={x} peak_rss_bytes={d}\n", .{ repeats, windows, perf.milliseconds(elapsed(io, start)), digest.final(), perf.peakRssBytes() });
}

fn fingerprintCodecBench(io: std.Io, seconds: usize) !void {
    if (seconds > 60) return error.InvalidArguments;
    const samples = try allocator.alloc(f32, seconds * 16000);
    defer allocator.free(samples);
    var random = std.Random.DefaultPrng.init(42);
    for (samples) |*sample| sample.* = random.random().float(f32) * 2 - 1;
    const landmarks = try fingerprint.fromSamples(allocator, samples);
    defer allocator.free(landmarks);
    const raw = try fingerprint.serializeRaw(allocator, landmarks);
    defer allocator.free(raw);
    const compact = try fingerprint.serialize(allocator, landmarks);
    defer allocator.free(compact);
    var encoding: [runs]u64 = undefined;
    var decoding: [runs]u64 = undefined;
    for (0..runs) |i| {
        var start = std.Io.Clock.awake.now(io);
        const bytes = try fingerprint.serialize(allocator, landmarks);
        encoding[i] = elapsed(io, start);
        defer allocator.free(bytes);
        start = std.Io.Clock.awake.now(io);
        const decoded = try fingerprint.deserialize(allocator, bytes);
        decoding[i] = elapsed(io, start);
        defer allocator.free(decoded);
        if (!std.mem.eql(fingerprint.Landmark, landmarks, decoded)) return error.FingerprintChanged;
    }
    report("fingerprint_encode", &encoding);
    report("fingerprint_decode", &decoding);
    std.debug.print("landmarks={d} raw_bytes={d} compact_bytes={d} canonical_digest={x} peak_rss_bytes={d}\n", .{ landmarks.len, raw.len, compact.len, std.hash.Wyhash.hash(0, raw), perf.peakRssBytes() });
}

fn benchHandle(path: []const u8) !*db.c.sqlite3 {
    const z = try allocator.dupeSentinel(u8, path, 0);
    defer allocator.free(z);
    var h: ?*db.c.sqlite3 = null;
    if (db.c.sqlite3_open(z, &h) != db.c.SQLITE_OK) {
        if (h) |v| _ = db.c.sqlite3_close_v2(v);
        return error.OpenFailed;
    }
    errdefer _ = db.c.sqlite3_close_v2(h);
    try db.registerVectorFunctions(h.?);
    return h.?;
}

fn benchScalar(h: *db.c.sqlite3, sql: [*:0]const u8) !i64 {
    var stmt: ?*db.c.sqlite3_stmt = null;
    if (db.c.sqlite3_prepare_v2(h, sql, -1, &stmt, null) != db.c.SQLITE_OK) return error.PrepareFailed;
    defer _ = db.c.sqlite3_finalize(stmt);
    if (db.c.sqlite3_step(stmt) != db.c.SQLITE_ROW) return error.StepFailed;
    return db.c.sqlite3_column_int64(stmt, 0);
}

fn trigramDetailBench(path: []const u8, count: usize) !void {
    try db.insertSyntheticBenchmarkFiles(count);
    const h = try benchHandle(path);
    defer _ = db.c.sqlite3_close_v2(h);
    if (db.c.sqlite3_exec(h, "CREATE VIRTUAL TABLE temp.trigram_none USING fts5(search_text,tokenize='trigram',detail=none,columnsize=0); INSERT INTO temp.trigram_none(rowid,search_text) SELECT id,search_text FROM files;", null, null, null) != db.c.SQLITE_OK) return error.ExecFailed;
    const full = try benchScalar(h, "SELECT COUNT(*) FROM files_trigram WHERE files_trigram MATCH 'impact'");
    var stmt: ?*db.c.sqlite3_stmt = null;
    if (db.c.sqlite3_prepare_v2(h, "SELECT COUNT(*) FROM temp.trigram_none WHERE trigram_none MATCH 'impact'", -1, &stmt, null) != db.c.SQLITE_OK) return error.PrepareFailed;
    defer _ = db.c.sqlite3_finalize(stmt);
    const rc = db.c.sqlite3_step(stmt);
    if (rc == db.c.SQLITE_ROW) return error.ExpectedUnsupportedPhrase;
    std.debug.print("full_phrase_matches={d} reduced_detail_error={s}\n", .{ full, db.c.sqlite3_errmsg(h) });
}

fn scanBench(io: std.Io, path: []const u8, count: usize, workers: u8) !void {
    const directory = try std.fmt.allocPrint(allocator, "{s}.audio", .{path});
    defer allocator.free(directory);
    try std.Io.Dir.cwd().createDir(io, directory, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    var wav: [46]u8 = @splat(0);
    @memcpy(wav[0..4], "RIFF");
    std.mem.writeInt(u32, wav[4..8], 38, .little);
    @memcpy(wav[8..20], "WAVEfmt \x10\x00\x00\x00");
    std.mem.writeInt(u16, wav[20..22], 1, .little);
    std.mem.writeInt(u16, wav[22..24], 1, .little);
    std.mem.writeInt(u32, wav[24..28], 16000, .little);
    std.mem.writeInt(u32, wav[28..32], 32000, .little);
    std.mem.writeInt(u16, wav[32..34], 2, .little);
    std.mem.writeInt(u16, wav[34..36], 16, .little);
    @memcpy(wav[36..40], "data");
    std.mem.writeInt(u32, wav[40..44], 2, .little);
    for (0..count) |row| {
        const name = try std.fmt.allocPrint(allocator, "{s}/impact-{d:0>8}.wav", .{ directory, row });
        defer allocator.free(name);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = &wav });
    }
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, directory, allocator);
    defer allocator.free(absolute);
    var start = std.Io.Clock.awake.now(io);
    try search.indexFolderWithOptions(allocator, 1, absolute, .{ .fast = true, .workers = workers });
    std.debug.print("scan_count={d} workers={d} first_scan_ms={d:.3}\n", .{ count, workers, perf.milliseconds(elapsed(io, start)) });
    start = std.Io.Clock.awake.now(io);
    try search.indexFolderWithOptions(allocator, 1, absolute, .{ .fast = true, .workers = workers });
    if (try db.countForFolder(1) != count) return error.ScanRegression;
    std.debug.print("unchanged_scan_ms={d:.3} peak_rss_bytes={d}\n", .{ perf.milliseconds(elapsed(io, start)), perf.peakRssBytes() });
}

// Isolates staging/publication costs from directory creation and audio reads.
fn stageBench(io: std.Io, path: []const u8, count: usize) !void {
    const root = "/benchmark/Professional Sound Effects Library/Collections/Field Recordings";
    const rows = try allocator.alloc(db.ScannedFile, count);
    defer allocator.free(rows);
    var initialized: usize = 0;
    defer for (rows[0..initialized]) |row| {
        allocator.free(row.path);
        allocator.free(row.relative_path);
    };
    for (rows, 0..) |*row, i| {
        const relative = try std.fmt.allocPrint(allocator, "Ambiences and Impacts/Session-{d:0>8}/impact-{d:0>8}.wav", .{ i, i });
        errdefer allocator.free(relative);
        const full = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ root, relative });
        // Retention needs a current identity and metadata row, as real scans record.
        row.* = .{ .path = full, .relative_path = relative, .name = std.fs.path.basename(relative), .search_text = "impact field recording", .duration_ms = 1000, .content_hash = @intCast(i + 1), .file_size = 2000, .mtime_ns = 1, .identity_kind = .sampled, .hash_algorithm = .wyhash_size_le64_v1, .metadata = .{} };
        initialized += 1;
    }
    try db.applyFolderIndex(1, rows);
    const wal = try std.fmt.allocPrint(allocator, "{s}-wal", .{path});
    defer allocator.free(wal);
    for ([_]bool{ false, true }) |changed| {
        const wal_before = (try std.Io.Dir.cwd().statFile(io, wal, .{})).size;
        var start = std.Io.Clock.awake.now(io);
        var stage = try db.IndexStage.init(1, null);
        defer stage.deinit();
        for (rows, 0..) |row, i| {
            if (changed and i % 10 == 0) {
                var update = row;
                update.content_hash += @intCast(count);
                update.mtime_ns = 2;
                try stage.append(update);
            } else if (!try stage.retainIfUnchanged(row.relative_path, row.file_size, row.mtime_ns)) return error.StageRegression;
        }
        const staged_ns = elapsed(io, start);
        var pages: ?*db.c.sqlite3_stmt = null;
        if (db.c.sqlite3_prepare_v2(stage.handle, "SELECT page_count*page_size FROM pragma_page_count(),pragma_page_size()", -1, &pages, null) != db.c.SQLITE_OK) return error.PrepareFailed;
        defer _ = db.c.sqlite3_finalize(pages);
        if (db.c.sqlite3_step(pages) != db.c.SQLITE_ROW) return error.StepFailed;
        const stage_bytes = db.c.sqlite3_column_int64(pages, 0);
        _ = db.c.sqlite3_reset(pages);
        start = std.Io.Clock.awake.now(io);
        try stage.publishAtRoot(root, null);
        const published_ns = elapsed(io, start);
        var writes: c_int = 0;
        var unused: c_int = 0;
        if (db.c.sqlite3_db_status(stage.handle, db.c.SQLITE_DBSTATUS_CACHE_WRITE, &writes, &unused, 0) != db.c.SQLITE_OK) return error.StepFailed;
        const wal_after = (try std.Io.Dir.cwd().statFile(io, wal, .{})).size;
        if (try db.countForFolder(1) != count) return error.StageRegression;
        std.debug.print("stage changed={} count={d} stage_ms={d:.3} publication_ms={d:.3} stage_bytes={d} stage_page_writes={d} wal_file_growth_bytes={d} peak_rss_bytes={d}\n", .{ changed, count, perf.milliseconds(staged_ns), perf.milliseconds(published_ns), stage_bytes, writes, wal_after -| wal_before, perf.peakRssBytes() });
    }
}

// Controlled professional-effect descriptors and deliberately imperfect vectors.
// This tests fusion, not a claim about real CLAP inference or audio relevance.
pub fn qualityBench(io: std.Io) !f64 {
    const File = struct { name: []const u8, search_text: []const u8, duration_ms: i32, folder: i32, embedding: []const f32 };
    const Judgment = struct { name: []const u8, grade: u8 };
    const Query = struct { text: []const u8, embedding: []const f32, folder: ?i32 = null, judgments: []const Judgment };
    const Fixture = struct { files: []const File, queries: []const Query };
    const parsed = try std.json.parseFromSlice(Fixture, allocator, @embedFile("fixtures/search-quality.json"), .{});
    defer parsed.deinit();
    const fixture = parsed.value;
    for ([_]i32{ 1, 2 }) |folder| {
        var rows: std.ArrayList(db.ScannedFile) = .empty;
        defer {
            for (rows.items) |row| allocator.free(row.path);
            rows.deinit(allocator);
        }
        for (fixture.files, 0..) |file, i| {
            if (file.folder != 1 and file.folder != 2) return error.InvalidQualityFixture;
            if (file.folder != folder) continue;
            const path = try std.fmt.allocPrint(allocator, "/quality/{d}/{s}", .{ folder, file.name });
            errdefer allocator.free(path);
            try rows.append(allocator, .{ .path = path, .relative_path = file.name, .name = file.name, .search_text = file.search_text, .duration_ms = file.duration_ms, .content_hash = @intCast(i + 1), .file_size = 1000, .mtime_ns = 1 });
        }
        try db.applyFolderIndex(folder, rows.items);
    }
    _ = try db.embeddings.setSemanticModel("benchmark/controlled-quality-v1", 8);
    for (fixture.files) |file| {
        const indexed = (try db.inspectFile(file.name)) orelse return error.InvalidQualityFixture;
        try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(indexed.id), indexed.content_hash, file.embedding);
    }
    var total: f64 = 0;
    var empty_results: usize = 0;
    const times = try allocator.alloc(u64, fixture.queries.len);
    defer allocator.free(times);
    for (fixture.queries, times) |query, *time| {
        var results: [10]main_c.WSResult = undefined;
        const start = std.Io.Clock.awake.now(io);
        const count = try search.searchWithEmbedding(allocator, query.text, query.embedding, query.folder, &results, results.len);
        time.* = elapsed(io, start);
        var actual: [10]u8 = undefined;
        const ideal = try allocator.alloc(u8, query.judgments.len);
        defer allocator.free(ideal);
        for (query.judgments, ideal) |judgment, *grade| {
            if (judgment.grade > 3) return error.InvalidQualityFixture;
            grade.* = judgment.grade;
        }
        for (results[0..count], 0..) |result, i| {
            actual[i] = 0;
            for (query.judgments) |judgment| if (std.mem.eql(u8, std.mem.sliceTo(&result.name, 0), judgment.name)) {
                actual[i] = judgment.grade;
                break;
            };
        }
        const score = relevance.ndcg10(actual[0..count], ideal);
        total += score;
        if (query.judgments.len == 0) empty_results += count;
        std.debug.print("quality_query=\"{s}\" ndcg@10={d:.3} count={d}\n", .{ query.text, score, count });
    }
    const mean = total / @as(f64, @floatFromInt(fixture.queries.len));
    report("quality_search", times);
    std.debug.print("quality_cases={d} mean_ndcg@10={d:.6} empty_query_results={d}\n", .{ fixture.queries.len, mean, empty_results });
    return mean;
}

pub const LexicalQuality = struct { ndcg: f64, recall: f64, false_positives: usize };

/// Fixed constructed judgments, independent of the vocabulary table. This is
/// a lexical control set, not held-out human judgments on a real audio library.
pub fn lexicalQualityBench() !LexicalQuality {
    const Judgment = struct { name: []const u8, grade: u8 };
    const Query = struct { text: []const u8, judgments: []const Judgment };
    const File = struct { name: []const u8, text: []const u8 };
    const Fixture = struct { files: []const File, queries: []const Query };
    const parsed = try std.json.parseFromSlice(Fixture, allocator, @embedFile("fixtures/lexical-quality.json"), .{});
    defer parsed.deinit();
    const fixture = parsed.value;
    const rows = try allocator.alloc(db.ScannedFile, fixture.files.len);
    defer allocator.free(rows);
    for (fixture.files, rows, 0..) |file, *row, i| row.* = .{ .path = file.name, .relative_path = file.name, .name = file.name, .search_text = file.text, .duration_ms = 1000, .content_hash = @intCast(i + 1), .file_size = 1, .mtime_ns = 1 };
    try db.applyFolderIndex(1, rows);
    var score: f64 = 0;
    var positives: usize = 0;
    var hits: usize = 0;
    var false_positives: usize = 0;
    for (fixture.queries) |query| {
        var results: [10]main_c.WSResult = undefined;
        const count = try search.search(allocator, query.text, 1, &results, results.len);
        var actual: [10]u8 = @splat(0);
        const ideal = try allocator.alloc(u8, query.judgments.len);
        defer allocator.free(ideal);
        for (query.judgments, ideal) |judgment, *grade| grade.* = judgment.grade;
        positives += query.judgments.len;
        for (results[0..count], 0..) |result, i| {
            for (query.judgments) |judgment| {
                if (std.mem.eql(u8, std.mem.sliceTo(&result.name, 0), judgment.name)) actual[i] = judgment.grade;
            }
            if (actual[i] > 0) hits += 1 else false_positives += 1;
        }
        score += relevance.ndcg10(actual[0..count], ideal);
    }
    const quality = LexicalQuality{ .ndcg = score / @as(f64, @floatFromInt(fixture.queries.len)), .recall = @as(f64, @floatFromInt(hits)) / @as(f64, @floatFromInt(positives)), .false_positives = false_positives };
    std.debug.print("lexical_quality queries={d} ndcg@10={d:.6} recall@10={d:.6} false_positives={d}\n", .{ fixture.queries.len, quality.ndcg, quality.recall, quality.false_positives });
    return quality;
}

fn elapsed(io: std.Io, start: std.Io.Timestamp) u64 {
    return @intCast(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds());
}

fn report(label: []const u8, times: []u64) void {
    std.mem.sort(u64, times, {}, std.sort.asc(u64));
    std.debug.print("{s}_ms p50={d:.3} p95={d:.3}\n", .{ label, perf.milliseconds(perf.percentile(times, 50)), perf.milliseconds(perf.percentile(times, 95)) });
}

// Generated warm-storage WAVs: metadata after 20 MiB PCM, no models/inference.
fn metadataScanBench(io: std.Io, path: []const u8, count: usize) !void {
    if (count > 256) return error.MetadataBenchmarkCountLimit;
    const directory = try std.fmt.allocPrint(allocator, "{s}.audio", .{path});
    defer allocator.free(directory);
    try std.Io.Dir.cwd().createDir(io, directory, .default_dir);
    defer std.Io.Dir.cwd().deleteTree(io, directory) catch {};
    const pcm_size = 20 * 1024 * 1024;
    const xml = "<BWFXML><NOTE>puerta suave café 東京</NOTE></BWFXML>";
    const size = 44 + pcm_size + 8 + xml.len + (xml.len & 1);
    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    @memset(bytes, 0);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], @intCast(size - 8), .little);
    @memcpy(bytes[8..24], "WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00");
    std.mem.writeInt(u32, bytes[24..28], 48000, .little);
    std.mem.writeInt(u32, bytes[28..32], 96000, .little);
    std.mem.writeInt(u16, bytes[32..34], 2, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], pcm_size, .little);
    @memcpy(bytes[44 + pcm_size ..][0..4], "iXML");
    std.mem.writeInt(u32, bytes[48 + pcm_size ..][0..4], xml.len, .little);
    @memcpy(bytes[52 + pcm_size ..][0..xml.len], xml);
    for (0..count) |row| {
        const name = try std.fmt.allocPrint(allocator, "{s}/opaque-{d}.wav", .{ directory, row });
        defer allocator.free(name);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = name, .data = bytes });
    }
    const absolute = try std.Io.Dir.cwd().realPathFileAlloc(io, directory, allocator);
    defer allocator.free(absolute);
    var read_bytes: u64 = 0;
    @import("audio_file.zig").bytes_read = &read_bytes;
    defer @import("audio_file.zig").bytes_read = null;
    for ([_][]const u8{ "initial", "changed", "unchanged" }, 0..) |label, pass| {
        if (pass == 1) for (0..count) |row| {
            const name = try std.fmt.allocPrint(allocator, "{s}/opaque-{d}.wav", .{ directory, row });
            defer allocator.free(name);
            var file = try std.Io.Dir.cwd().openFile(io, name, .{ .mode = .read_write });
            defer file.close(io);
            const stat = try file.stat(io);
            try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .{ .nanoseconds = stat.mtime.nanoseconds + std.time.ns_per_s } } });
        };
        read_bytes = 0;
        const start = std.Io.Clock.awake.now(io);
        try search.indexFolder(allocator, 1, absolute);
        std.debug.print("metadata_{s} count={d} ms={d:.3} reader_bytes={d}\n", .{ label, count, perf.milliseconds(elapsed(io, start)), read_bytes });
    }
    const h = try benchHandle(path);
    defer _ = db.c.sqlite3_close_v2(h);
    const pages = try benchScalar(h, "PRAGMA page_count");
    const page_size = try benchScalar(h, "PRAGMA page_size");
    std.debug.print("metadata_catalog_bytes={d} peak_rss_bytes={d}\n", .{ pages * page_size, perf.peakRssBytes() });
}
