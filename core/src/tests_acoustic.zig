//! Acoustic tests, split from tests.zig.
const std = @import("std");
const db = @import("db.zig");
const audio = @import("audio.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const clap_audio = @import("clap_audio.zig");
const fingerprint = @import("fingerprint.zig");
const acoustic = @import("acoustic.zig");
const host_audio = @import("host_audio.zig");
const c = db.c;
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

fn writeToneWav(dir: std.Io.Dir, relative_path: []const u8, rate: u32, frequency: f64, seconds: u32) !void {
    const frames = rate * seconds;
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
        const value: i16 = @intFromFloat(26_000.0 * @sin(2.0 * std.math.pi * frequency * @as(f64, @floatFromInt(i)) / rate));
        std.mem.writeInt(i16, bytes[44 + i * 2 ..][0..2], value, .little);
    }
    try dir.writeFile(io, .{ .sub_path = relative_path, .data = bytes });
}

fn resultCandidateName(candidate: *const db.Candidate) []const u8 {
    return std.mem.sliceTo(&candidate.name, 0);
}

test "failed fingerprint edge publication rolls back analysis and leaves work pending" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.insertSyntheticBenchmarkFiles(2);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm("test/queue-atomic");
    const landmarks = [_]fingerprint.Landmark{ .{ .hash = 1, .frame = 1 }, .{ .hash = 2, .frame = 2 }, .{ .hash = 3, .frame = 3 } };
    const blob = try fingerprint.serialize(allocator, &landmarks);
    defer allocator.free(blob);
    const selected = try fingerprint.selectors(allocator, &landmarks);
    defer allocator.free(selected);
    const bad_edge = [_]db.fingerprints.AcousticEdge{.{ .other_file_id = 999, .score_ppm = 200_000, .aligned = 10 }};
    try std.testing.expectError(error.InsertFailed, db.fingerprints.upsertFingerprintWithEdges(algorithm, 1, 1, blob, selected, &bad_edge));
    try std.testing.expectEqual(@as(?db.fingerprints.FingerprintBlob, null), try db.fingerprints.loadFingerprint(allocator, algorithm, 1));
    const pending = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, pending);
    try std.testing.expectEqual(@as(usize, 2), pending.len);
    try db.fingerprints.upsertFingerprintWithEdges(algorithm, 1, 1, blob, selected, &.{});
    const completed = try db.fingerprints.pendingFingerprintFiles(allocator, algorithm, null, 16);
    defer db.embeddings.freePendingSemanticFiles(allocator, completed);
    try std.testing.expectEqual(@as(usize, 1), completed.len);
    try std.testing.expectEqual(@as(i32, 2), completed[0].id);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "fingerprint sinc resampler rejects above-Nyquist aliases" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeToneWav(fixture.tmp.dir, "alias.wav", 48_000, 12_000, 1);
    const path = try fixture.path("alias.wav");
    defer allocator.free(path);
    const canonical = try clap_audio.decodeFingerprintFile(allocator, io, path);
    defer allocator.free(canonical);
    var energy: f64 = 0;
    for (canonical[128 .. canonical.len - 128]) |sample| energy += @as(f64, sample) * sample;
    const rms = @sqrt(energy / @as(f64, @floatFromInt(canonical.len - 256)));
    try std.testing.expect(rms < 0.08);
}

test "fuzzy landmark neighborhoods tolerate one quantization step without carry" {
    var query: [6]fingerprint.Landmark = undefined;
    var near: [6]fingerprint.Landmark = undefined;
    var far: [6]fingerprint.Landmark = undefined;
    const query_hash: u32 = 10 | (20 << 8) | (5 << 16);
    const near_hash: u32 = 11 | (19 << 8) | (6 << 16);
    const far_hash: u32 = 12 | (20 << 8) | (5 << 16);
    for (0..6) |index| {
        query[index] = .{ .hash = query_hash, .frame = @intCast(index * 10) };
        near[index] = .{ .hash = near_hash, .frame = @intCast(index * 10 + 4) };
        far[index] = .{ .hash = far_hash, .frame = @intCast(index * 10 + 4) };
    }
    const match = try fingerprint.compare(allocator, &query, &near);
    try std.testing.expect(match.highConfidence());
    try std.testing.expectEqual(@as(i32, 4), match.offset_frames);
    try std.testing.expect(!(try fingerprint.compare(allocator, &query, &far)).highConfidence());
    const one_reference = [_]fingerprint.Landmark{near[0]};
    const asymmetric = try fingerprint.compare(allocator, &query, &one_reference);
    try std.testing.expectEqual(@as(u32, 1), asymmetric.aligned);
    try std.testing.expect(!asymmetric.highConfidence());
    var storage: [27]u32 = undefined;
    const boundary = fingerprint.neighborHashes(0, &storage);
    try std.testing.expectEqual(@as(usize, 8), boundary.len);
    try std.testing.expect(std.sort.isSorted(u32, boundary, {}, std.sort.asc(u32)));
}

test "batched fingerprint neighborhoods preserve fuzzy and folder-filtered retrieval" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files_a = [_]db.ScannedFile{.{
        .path = "/batch/a.wav",
        .relative_path = "a.wav",
        .name = "a.wav",
        .search_text = "a wav",
        .duration_ms = 1000,
        .content_hash = 101,
        .file_size = 100,
        .mtime_ns = 1,
    }};
    const files_b = [_]db.ScannedFile{.{
        .path = "/batch/b.wav",
        .relative_path = "b.wav",
        .name = "b.wav",
        .search_text = "b wav",
        .duration_ms = 1000,
        .content_hash = 202,
        .file_size = 100,
        .mtime_ns = 1,
    }};
    try db.applyFolderIndex(41, &files_a);
    try db.applyFolderIndex(42, &files_b);
    const a_id: i32 = @intCast((try db.inspectFile("a.wav")).?.id);
    const b_id: i32 = @intCast((try db.inspectFile("b.wav")).?.id);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const query_hash: u32 = 0x0008_1010;
    var neighborhood_storage: [27]u32 = undefined;
    const neighborhood = fingerprint.neighborHashes(query_hash, &neighborhood_storage);
    const stored_hash = for (neighborhood) |hash| {
        if (hash != query_hash) break hash;
    } else unreachable;
    const landmark = [_]fingerprint.Landmark{.{ .hash = stored_hash, .frame = 1 }};
    const blob = try fingerprint.serialize(allocator, &landmark);
    defer allocator.free(blob);
    try db.fingerprints.upsertFingerprint(algorithm_id, a_id, 101, blob, &.{stored_hash});
    try db.fingerprints.upsertFingerprint(algorithm_id, b_id, 202, blob, &.{stored_hash});

    const all = try db.fingerprints.fingerprintCandidateIds(allocator, algorithm_id, &.{query_hash}, null, 8);
    defer allocator.free(all);
    try std.testing.expectEqualSlices(i32, &.{ a_id, b_id }, all);
    const folder_a = try db.fingerprints.fingerprintCandidateIds(allocator, algorithm_id, &.{query_hash}, 41, 8);
    defer allocator.free(folder_a);
    try std.testing.expectEqualSlices(i32, &.{a_id}, folder_a);
    const folder_missing = try db.fingerprints.fingerprintCandidateIds(allocator, algorithm_id, &.{query_hash}, 99, 8);
    defer allocator.free(folder_missing);
    try std.testing.expectEqual(@as(usize, 0), folder_missing.len);
}

test "multi-window planner covers beginning and end with bounded memory" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeFingerprintWav(fixture.tmp.dir, "multi.wav", 48_000, 0, 25.0, 0.8, false);
    const path = try fixture.path("multi.wav");
    defer allocator.free(path);
    var reader = try clap_audio.WindowReader.initFile(allocator, io, path);
    defer reader.deinit();
    try std.testing.expectEqual(@as(usize, 3), reader.count());
    const window = try allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
    defer allocator.free(window);
    var checksums: [3]u64 = undefined;
    var index: usize = 0;
    while (try reader.next(window)) {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.sliceAsBytes(window));
        checksums[index] = hasher.final();
        index += 1;
    }
    try std.testing.expectEqual(@as(usize, 3), index);
    try std.testing.expect(checksums[0] != checksums[2]);
}

test "landmark fingerprints survive gain trimming and reject unrelated audio" {
    const sample_rate = 48_000;
    const source = try allocator.alloc(f32, sample_rate * 3);
    defer allocator.free(source);
    const unrelated = try allocator.alloc(f32, source.len);
    defer allocator.free(unrelated);
    for (source, unrelated, 0..) |*sample, *other, i| {
        const t = @as(f64, @floatFromInt(i)) / sample_rate;
        const sweep_phase = 2.0 * std.math.pi * (180.0 * t + 310.0 * t * t);
        const pulse = if (i % 12_000 < 500) @as(f64, 0.35) * @sin(2.0 * std.math.pi * 1900.0 * t) else 0;
        sample.* = @floatCast(0.45 * @sin(sweep_phase) + pulse);
        other.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * (73.0 * t + 57.0 * t * t)) + 0.2 * @sin(2.0 * std.math.pi * (111.0 * t + 31.0 * t * t)));
    }
    const gained = try allocator.alloc(f32, source.len);
    defer allocator.free(gained);
    for (source, gained) |value, *dest| dest.* = value * 0.18;
    const trim = source[12_345 .. source.len - 7_777];

    const original_fp = try fingerprint.fromSamples(allocator, source);
    defer allocator.free(original_fp);
    const gain_fp = try fingerprint.fromSamples(allocator, gained);
    defer allocator.free(gain_fp);
    const trim_fp = try fingerprint.fromSamples(allocator, trim);
    defer allocator.free(trim_fp);
    const unrelated_fp = try fingerprint.fromSamples(allocator, unrelated);
    defer allocator.free(unrelated_fp);

    const gain_match = try fingerprint.compare(allocator, original_fp, gain_fp);
    const trim_match = try fingerprint.compare(allocator, original_fp, trim_fp);
    const negative = try fingerprint.compare(allocator, original_fp, unrelated_fp);
    try std.testing.expect(gain_match.highConfidence());
    try std.testing.expect(trim_match.highConfidence());
    try std.testing.expect(gain_match.score_ppm > 900_000);
    try std.testing.expect(trim_match.score_ppm > negative.score_ppm * 4);
    try std.testing.expect(!negative.highConfidence());

    const encoded = try fingerprint.serialize(allocator, original_fp);
    defer allocator.free(encoded);
    const decoded = try fingerprint.deserialize(allocator, encoded);
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(fingerprint.Landmark, original_fp, decoded);
}

test "acoustic indexing rebuilds groups once across internal file batches" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "group-batches", .default_dir);
    for (0..18) |index| {
        const relative = try std.fmt.allocPrint(allocator, "group-batches/clip-{d}.wav", .{index});
        defer allocator.free(relative);
        try writeFingerprintWav(fixture.tmp.dir, relative, 16_000, 0, 1.0, 1.0, false);
    }
    try openFixture(&fixture);
    const folder = try fixture.path("group-batches");
    defer allocator.free(folder);
    try search.indexFolder(allocator, 77, folder);
    const before = db.fingerprints.acousticGroupRebuildSerialForTests();
    var successful: usize = 0;
    for (0..18) |batch| {
        const indexed = try acoustic.indexPending(allocator, 77, 1);
        successful += indexed.successful;
        if (batch < 17)
            try std.testing.expectEqual(before, db.fingerprints.acousticGroupRebuildSerialForTests());
    }
    try std.testing.expectEqual(@as(usize, 18), successful);
    try std.testing.expectEqual(before +% 1, db.fingerprints.acousticGroupRebuildSerialForTests());
}

test "fingerprint indexing identifies resampled level-shifted and trimmed WAV variants" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "fingerprints", .default_dir);
    try writeFingerprintWav(fixture.tmp.dir, "fingerprints/source.wav", 48_000, 0, 3.0, 1.0, false);
    try writeFingerprintWav(fixture.tmp.dir, "fingerprints/resampled-gain.wav", 44_100, 0, 3.0, 0.2, false);
    try writeFingerprintWav(fixture.tmp.dir, "fingerprints/trimmed.wav", 48_000, 0.23, 2.55, 0.7, false);
    try writeFingerprintAiff(fixture.tmp.dir, "fingerprints/container-variant.aiff", 48_000, 3.0, 0.8);
    try writeFingerprintWav(fixture.tmp.dir, "fingerprints/unrelated.wav", 48_000, 0, 3.0, 1.0, true);
    try openFixture(&fixture);
    const folder = try fixture.path("fingerprints");
    defer allocator.free(folder);
    try search.indexFolder(allocator, 1, folder);
    const indexed = try acoustic.indexPending(allocator, 1, 0);
    try std.testing.expectEqual(@as(usize, 5), indexed.successful);
    try std.testing.expectEqual(@as(usize, 0), indexed.failed);
    const source_path = try fixture.path("fingerprints/source.wav");
    defer allocator.free(source_path);
    const matches = try acoustic.searchPath(allocator, source_path, 1, 8);
    defer allocator.free(matches);
    var family_hits: usize = 0;
    var false_positives: usize = 0;
    for (matches) |match| {
        if (match.fingerprint_score_ppm < 120_000 or match.fingerprint_votes < 6) continue;
        const name = resultCandidateName(&match.candidate);
        if (std.mem.eql(u8, name, "source.wav") or std.mem.eql(u8, name, "resampled-gain.wav") or std.mem.eql(u8, name, "trimmed.wav") or std.mem.eql(u8, name, "container-variant.aiff"))
            family_hits += 1
        else
            false_positives += 1;
    }
    try std.testing.expectEqual(@as(usize, 4), family_hits);
    try std.testing.expectEqual(@as(usize, 0), false_positives);
    try std.testing.expect(matches.len >= 4);
    for (matches[0..4]) |match| {
        const name = resultCandidateName(&match.candidate);
        try std.testing.expect(std.mem.eql(u8, name, "source.wav") or std.mem.eql(u8, name, "resampled-gain.wav") or std.mem.eql(u8, name, "trimmed.wav") or std.mem.eql(u8, name, "container-variant.aiff"));
    }
    const source_id: i32 = @intCast((try db.inspectFile("source.wav")).?.id);
    const group = (try acoustic.groupInfo(allocator, source_id)).?;
    try std.testing.expectEqual(@as(u32, 4), group.member_count);

    const source_z = try allocator.dupeSentinel(u8, source_path, 0);
    defer allocator.free(source_z);
    var abi_results = std.mem.zeroes([4]main_c.WSExampleResult);
    for (&abi_results) |*result| result.struct_size = @sizeOf(main_c.WSExampleResult);
    // Native hosts can call from 512 KiB worker stacks. Keep the C path on
    // that stack size so large sorting scratch buffers cannot regress.
    var abi_count: c_int = -1;
    const example_worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, struct {
        fn run(path: [*:0]const u8, results: *[4]main_c.WSExampleResult, count: *c_int) void {
            count.* = main_c.superseded.ws_search_by_example(path, 1, results, results.len);
        }
    }.run, .{ source_z.ptr, &abi_results, &abi_count });
    example_worker.join();
    try std.testing.expect(abi_count >= 3);
    var text_results = std.mem.zeroes([4]main_c.WSResult);
    var text_count: c_int = -1;
    const text_worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, struct {
        fn run(results: *[4]main_c.WSResult, count: *c_int) void {
            count.* = main_c.superseded.ws_search("trimmed", 1, results, results.len);
        }
    }.run, .{ &text_results, &text_count });
    text_worker.join();
    try std.testing.expectEqual(@as(c_int, 1), text_count);
    var found_trimmed_offset = false;
    for (abi_results[0..@intCast(abi_count)]) |*item| {
        if (std.mem.eql(u8, resultName(&item.result), "trimmed.wav")) {
            try std.testing.expect(@abs(item.offset_ms) >= 150 and @abs(item.offset_ms) <= 350);
            found_trimmed_offset = true;
        }
    }
    try std.testing.expect(found_trimmed_offset);
    const pcm = try allocator.alloc(f32, 48_000 * 3);
    defer allocator.free(pcm);
    for (pcm, 0..) |*sample, i| {
        const t = @as(f64, @floatFromInt(i)) / 48_000.0;
        sample.* = @floatCast(0.45 * @sin(2.0 * std.math.pi * (180.0 * t + 330.0 * t * t)) + (if (@mod(t, 0.2) < 0.008) 0.3 * @sin(2.0 * std.math.pi * 2100.0 * t) else 0));
    }
    for (&abi_results) |*result| result.struct_size = @sizeOf(main_c.WSExampleResult);
    abi_count = -1;
    const pcm_worker = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, struct {
        fn run(samples: []const f32, results: *[4]main_c.WSExampleResult, count: *c_int) void {
            count.* = main_c.superseded.ws_search_by_example_pcm(samples.ptr, samples.len, 1, 48_000, 1, results, results.len);
        }
    }.run, .{ pcm, &abi_results, &abi_count });
    pcm_worker.join();
    try std.testing.expect(abi_count >= 4);
    var abi_group = std.mem.zeroes(main_c.WSAcousticGroup);
    abi_group.struct_size = @sizeOf(main_c.WSAcousticGroup);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_acoustic_group(source_id, &abi_group));
    try std.testing.expectEqual(@as(u32, 4), abi_group.member_count);
}

test "schema v10 fingerprints retrieve trimmed source families and group robust duplicates" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const scanned = [_]db.ScannedFile{
        .{ .path = "/source.wav", .relative_path = "source.wav", .name = "source.wav", .search_text = "source wav", .duration_ms = 3000, .content_hash = 101, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/trimmed.wav", .relative_path = "trimmed.wav", .name = "trimmed.wav", .search_text = "trimmed wav", .duration_ms = 2500, .content_hash = 102, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/other.wav", .relative_path = "other.wav", .name = "other.wav", .search_text = "other wav", .duration_ms = 3000, .content_hash = 103, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, &scanned);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const samples = try allocator.alloc(f32, 48_000 * 3);
    defer allocator.free(samples);
    const other = try allocator.alloc(f32, samples.len);
    defer allocator.free(other);
    for (samples, other, 0..) |*sample, *negative, i| {
        const t = @as(f64, @floatFromInt(i)) / 48_000.0;
        sample.* = @floatCast(0.5 * @sin(2.0 * std.math.pi * (170.0 * t + 400.0 * t * t)) + (if (i % 9000 < 400) @as(f64, 0.3) * @sin(2.0 * std.math.pi * 2300.0 * t) else 0));
        negative.* = @floatCast(0.6 * @sin(2.0 * std.math.pi * (91.0 * t + 65.0 * t * t)));
    }
    const fingerprints = [_][]fingerprint.Landmark{
        try fingerprint.fromSamples(allocator, samples),
        try fingerprint.fromSamples(allocator, samples[11_111 .. samples.len - 5_555]),
        try fingerprint.fromSamples(allocator, other),
    };
    defer for (fingerprints) |items| allocator.free(items);
    for (fingerprints, scanned) |items, file| {
        const blob = try fingerprint.serialize(allocator, items);
        defer allocator.free(blob);
        const selected = try fingerprint.selectors(allocator, items);
        defer allocator.free(selected);
        const id: i32 = @intCast((try db.inspectFile(file.relative_path)).?.id);
        try db.fingerprints.upsertFingerprint(algorithm_id, id, file.content_hash, blob, selected);
    }
    const source_id_for_edge: i32 = @intCast((try db.inspectFile("source.wav")).?.id);
    const trimmed_id_for_edge: i32 = @intCast((try db.inspectFile("trimmed.wav")).?.id);
    const edge_match = try fingerprint.compare(allocator, fingerprints[0], fingerprints[1]);
    try db.fingerprints.replaceAcousticEdges(algorithm_id, source_id_for_edge, &.{.{
        .other_file_id = trimmed_id_for_edge,
        .score_ppm = edge_match.score_ppm,
        .aligned = edge_match.aligned,
    }});
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    const matches = try acoustic.searchLandmarks(allocator, fingerprints[0], null, 8);
    defer allocator.free(matches);
    try std.testing.expect(matches.len >= 2);
    try std.testing.expectEqualStrings("source.wav", resultCandidateName(&matches[0].candidate));
    try std.testing.expect(matches[0].fingerprint_score_ppm > 900_000);
    try std.testing.expectEqualStrings("trimmed.wav", resultCandidateName(&matches[1].candidate));
    try std.testing.expect(matches[1].fingerprint_score_ppm >= 120_000);
    const source_id: i32 = @intCast((try db.inspectFile("source.wav")).?.id);
    const group = (try acoustic.groupInfo(allocator, source_id)).?;
    try std.testing.expectEqual(@as(u32, 2), group.member_count);
    try std.testing.expect(group.confidence_ppm >= 120_000);

    // A durable dirty state is rebuilt once at operation completion even when
    // no fingerprint files remain pending.
    try db.fingerprints.replaceAcousticEdges(algorithm_id, source_id_for_edge, &.{.{
        .other_file_id = trimmed_id_for_edge,
        .score_ppm = edge_match.score_ppm,
        .aligned = edge_match.aligned,
    }});
    try std.testing.expect(try db.fingerprints.acousticGroupsDirty(algorithm_id));
    try std.testing.expect((try db.fingerprints.acousticGroupInfo(algorithm_id, source_id)) == null);
    const maintenance = try acoustic.indexPending(allocator, null, 0);
    try std.testing.expectEqual(@as(usize, 0), maintenance.successful);
    try std.testing.expect(!(try db.fingerprints.acousticGroupsDirty(algorithm_id)));
    try std.testing.expectEqual(@as(u32, 2), (try db.fingerprints.acousticGroupInfo(algorithm_id, source_id)).?.member_count);
}

test "persistent acoustic families are transitive and split after bridge deletion" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const rows = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "a wav", .duration_ms = 1, .content_hash = 1, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/b.wav", .relative_path = "b.wav", .name = "b.wav", .search_text = "b wav", .duration_ms = 1, .content_hash = 2, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/c.wav", .relative_path = "c.wav", .name = "c.wav", .search_text = "c wav", .duration_ms = 1, .content_hash = 3, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(1, rows[0..1]);
    try db.applyFolderIndex(2, rows[1..2]);
    try db.applyFolderIndex(3, rows[2..3]);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const landmarks = [_]fingerprint.Landmark{ .{ .hash = 1, .frame = 1 }, .{ .hash = 2, .frame = 2 }, .{ .hash = 3, .frame = 3 }, .{ .hash = 4, .frame = 4 }, .{ .hash = 5, .frame = 5 }, .{ .hash = 6, .frame = 6 } };
    const blob = try fingerprint.serialize(allocator, &landmarks);
    defer allocator.free(blob);
    const selected = try fingerprint.selectors(allocator, &landmarks);
    defer allocator.free(selected);
    var ids: [3]i32 = undefined;
    for (rows, 0..) |row, index| {
        ids[index] = @intCast((try db.inspectFile(row.relative_path)).?.id);
        try db.fingerprints.upsertFingerprint(algorithm_id, ids[index], row.content_hash, blob, selected);
    }
    try db.fingerprints.replaceAcousticEdges(algorithm_id, ids[0], &.{.{ .other_file_id = ids[1], .score_ppm = 800_000, .aligned = 20 }});
    try db.fingerprints.replaceAcousticEdges(algorithm_id, ids[1], &.{
        .{ .other_file_id = ids[0], .score_ppm = 800_000, .aligned = 20 },
        .{ .other_file_id = ids[2], .score_ppm = 700_000, .aligned = 18 },
    });
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    for (ids) |id| {
        const group = (try db.fingerprints.acousticGroupInfo(algorithm_id, id)).?;
        try std.testing.expectEqual(@as(i64, ids[0]), group.group_id);
        try std.testing.expectEqual(@as(u32, 3), group.member_count);
    }
    db.close();
    try openFixture(&fixture);
    try std.testing.expectEqual(@as(u32, 3), (try db.fingerprints.acousticGroupInfo(algorithm_id, ids[2])).?.member_count);
    try db.removeFolder(2);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    try std.testing.expectEqual(@as(u32, 1), (try db.fingerprints.acousticGroupInfo(algorithm_id, ids[0])).?.member_count);
    try std.testing.expectEqual(@as(u32, 1), (try db.fingerprints.acousticGroupInfo(algorithm_id, ids[2])).?.member_count);
}

test "full integrity detects fingerprint posting corruption" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{ .path = "/integrity.wav", .relative_path = "integrity.wav", .name = "integrity.wav", .search_text = "integrity wav", .duration_ms = 1, .content_hash = 88, .file_size = 1, .mtime_ns = 1 }};
    try db.applyFolderIndex(1, &files);
    const file_id: i32 = @intCast((try db.inspectFile("integrity.wav")).?.id);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const landmarks = [_]fingerprint.Landmark{
        .{ .hash = 1, .frame = 0 }, .{ .hash = 2, .frame = 1 }, .{ .hash = 3, .frame = 2 },
        .{ .hash = 4, .frame = 3 }, .{ .hash = 5, .frame = 4 }, .{ .hash = 6, .frame = 5 },
    };
    const blob = try fingerprint.serialize(allocator, &landmarks);
    defer allocator.free(blob);
    const selected = try fingerprint.selectors(allocator, &landmarks);
    defer allocator.free(selected);
    try db.fingerprints.upsertFingerprint(algorithm_id, file_id, 88, blob, selected);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    db.close();
    try rawExec(fixture.db_path, "UPDATE fingerprint_postings SET token_hash=token_hash+1000000 WHERE token_hash=(SELECT MIN(token_hash) FROM fingerprint_postings);");
    try openFixture(&fixture);
    try std.testing.expect((try db.backup.integrityCheck(true)).errors_found > 0);
}

test "fingerprint postings and candidate memory obey hard budgets under common-selector fallback" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const count = db.fingerprints.FINGERPRINT_CANDIDATE_BUDGET + 512;
    try db.insertSyntheticBenchmarkFiles(count);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const selectors = [_]u32{ 0x101010, 0x202020, 0x303030, 0x3f4040 };
    const blob = try fingerprint.serialize(allocator, &.{.{ .hash = selectors[0], .frame = 1 }});
    defer allocator.free(blob);
    for (0..count) |i| try db.fingerprints.upsertFingerprint(algorithm, @intCast(i + 1), @intCast(i + 1), blob, &selectors);
    var stats = db.fingerprints.FingerprintCandidateStats{};
    const ids = try db.fingerprints.fingerprintCandidateIdsWithStats(allocator, algorithm, &selectors, null, 64, &stats);
    defer allocator.free(ids);
    try std.testing.expect(stats.capped);
    try std.testing.expectEqual(db.fingerprints.FINGERPRINT_POSTING_BUDGET, stats.postings_read);
    try std.testing.expectEqual(db.fingerprints.FINGERPRINT_CANDIDATE_BUDGET, stats.peak_candidates);
    try std.testing.expectEqual(@as(usize, 64), ids.len);
    for (ids, 0..) |id, i| try std.testing.expectEqual(@as(i32, @intCast(i + 1)), id);
}

test "five-minute fingerprint input uses bounded PCM memory and rejects duration before payload reads" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var header: [44]u8 = @splat(0);
    const frames = 300 * 16000;
    @memcpy(header[0..4], "RIFF");
    std.mem.writeInt(u32, header[4..8], 36 + frames * 4, .little);
    @memcpy(header[8..20], "WAVEfmt \x10\x00\x00\x00");
    std.mem.writeInt(u16, header[20..22], 3, .little);
    std.mem.writeInt(u16, header[22..24], 1, .little);
    std.mem.writeInt(u32, header[24..28], 16000, .little);
    std.mem.writeInt(u32, header[28..32], 64000, .little);
    std.mem.writeInt(u16, header[32..34], 4, .little);
    std.mem.writeInt(u16, header[34..36], 32, .little);
    @memcpy(header[36..40], "data");
    std.mem.writeInt(u32, header[40..44], frames * 4, .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "bounded.wav", .data = &header });
    {
        const file = try fixture.tmp.dir.openFile(io, "bounded.wav", .{ .mode = .read_write });
        defer file.close(io);
        try file.setLength(io, 44 + frames * 4);
    }
    const path = try fixture.path("bounded.wav");
    defer allocator.free(path);
    const memory = try allocator.alloc(u8, 1024 * 1024);
    defer allocator.free(memory);
    var fixed = std.heap.FixedBufferAllocator.init(memory);
    // Silence is rejected for insufficient detail after the complete timeline;
    // an attempted 19.2 MB PCM allocation would instead fail this 1 MiB budget.
    try std.testing.expectError(error.InsufficientFingerprintDetail, fingerprint.fromFile(fixed.allocator(), io, path));
    std.mem.writeInt(u32, header[4..8], 36 + (frames + 16000) * 4, .little);
    std.mem.writeInt(u32, header[40..44], (frames + 16000) * 4, .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "bounded.wav", .data = &header });
    {
        const file = try fixture.tmp.dir.openFile(io, "bounded.wav", .{ .mode = .read_write });
        defer file.close(io);
        try file.setLength(io, 44 + (frames + 16000) * 4);
    }
    var reads: u64 = 0;
    @import("audio_file.zig").bytes_read = &reads;
    defer @import("audio_file.zig").bytes_read = null;
    try std.testing.expectError(error.FingerprintDurationLimit, fingerprint.fromFile(allocator, io, path));
    try std.testing.expect(reads < 1024);
}

test "legacy fingerprint repacking resumes across migration cancellation reopen and backup restore" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/a.wav", .relative_path = "a.wav", .name = "a.wav", .search_text = "a", .duration_ms = 1000, .content_hash = 101, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/b.wav", .relative_path = "b.wav", .name = "b.wav", .search_text = "b", .duration_ms = 1000, .content_hash = 102, .file_size = 1, .mtime_ns = 1 },
    };
    try db.applyFolderIndex(82, &files);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    var landmarks: [200]fingerprint.Landmark = undefined;
    for (&landmarks, 0..) |*landmark, i| landmark.* = .{ .hash = @intCast(i / 25), .frame = @intCast((i % 25) * 32) };
    const raw = try fingerprint.serializeRaw(allocator, &landmarks);
    defer allocator.free(raw);
    const selectors = try fingerprint.selectors(allocator, &landmarks);
    defer allocator.free(selectors);
    var ids: [2]i32 = undefined;
    for (files, 0..) |file, i| {
        ids[i] = @intCast((try db.inspectFile(file.relative_path)).?.id);
        try db.fingerprints.upsertFingerprint(algorithm_id, ids[i], file.content_hash, raw, selectors);
    }
    try db.fingerprints.replaceAcousticEdges(algorithm_id, ids[0], &.{.{ .other_file_id = ids[1], .score_ppm = 900000, .aligned = 32 }});
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ "PRAGMA user_version=13;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    try std.testing.expectEqual(@as(i64, 2), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM file_fingerprints WHERE storage_version=0"));
    const first = try db.repackFingerprints(allocator, 1);
    try std.testing.expectEqual(@as(u32, 1), first.processed_count);
    try std.testing.expect(first.bytes_after < first.bytes_before);
    try std.testing.expectEqual(@as(u32, 2), (try db.fingerprints.acousticGroupInfo(algorithm_id, ids[0])).?.member_count);
    try std.testing.expectEqual(@as(i64, 0), (try db.fingerprints.fingerprintStatus(algorithm_id)).pending);
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    main_c.ws_query_cancel(request);
    var outcome = std.mem.zeroes(main_c.WSFingerprintStorageResult);
    outcome.struct_size = @sizeOf(main_c.WSFingerprintStorageResult);
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_fingerprint_storage_repack_v1(request, 16, &outcome));
    try std.testing.expectEqual(@as(i64, 1), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM file_fingerprints WHERE storage_version=0"));
    const backup = try fixture.path("mixed.sqlite");
    defer allocator.free(backup);
    try db.backup.backupTo(backup);
    db.close();
    try openFixture(&fixture);
    const fresh = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(fresh);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_fingerprint_storage_repack_v1(fresh, 16, &outcome));
    try std.testing.expectEqual(@as(u32, 1), outcome.processed_count);
    try db.backup.restoreFrom(backup);
    try std.testing.expectEqual(@as(i64, 1), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM file_fingerprints WHERE storage_version=0"));
    _ = try db.repackFingerprints(allocator, 16);
    const stored = (try db.fingerprints.loadFingerprint(allocator, algorithm_id, ids[1])).?;
    defer allocator.free(stored.landmarks);
    const decoded = try fingerprint.deserialize(allocator, stored.landmarks);
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(fingerprint.Landmark, &landmarks, decoded);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    try rawExec(fixture.db_path, "UPDATE file_fingerprints SET landmarks=zeroblob(length(landmarks)),storage_version=0 WHERE file_id=1;");
    try std.testing.expect((try db.backup.integrityCheck(false)).errors_found > 0);
    try std.testing.expectError(error.InvalidFingerprintBlob, db.repackFingerprints(allocator, 1));
    const corrupt = try fixture.path("corrupt-codec.sqlite");
    defer allocator.free(corrupt);
    try db.backup.backupTo(corrupt);
    try std.testing.expectError(error.InvalidFingerprintBlob, db.backup.restoreFrom(corrupt));
    try db.backup.restoreFrom(backup);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    const Hooks = struct {
        var changed: [2]db.ScannedFile = undefined;
        var failure: ?anyerror = null;
        fn changeSource() void {
            db.Testing.before_fingerprint_repack_publish = null;
            db.applyFolderIndex(82, &changed) catch |err| {
                failure = err;
            };
        }
    };
    Hooks.changed = files;
    Hooks.changed[1].content_hash = 103;
    Hooks.changed[1].file_size = 2;
    Hooks.changed[1].mtime_ns = 2;
    db.Testing.before_fingerprint_repack_publish = Hooks.changeSource;
    defer db.Testing.before_fingerprint_repack_publish = null;
    try std.testing.expectError(error.StaleContentHash, db.repackFingerprints(allocator, 1));
    try std.testing.expect(Hooks.failure == null);
    try std.testing.expect((try db.fingerprints.loadFingerprint(allocator, algorithm_id, ids[1])) == null);
    try std.testing.expectEqual(@as(i64, 1), (try db.fingerprints.fingerprintStatus(algorithm_id)).pending);
}

test "host-decoded compressed files publish the same fingerprint and join duplicate groups" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    defer host_audio.setEnabled(false) catch {};
    try fixture.tmp.dir.createDir(io, "host", .default_dir);
    try fixture.tmp.dir.createDir(io, "expected", .default_dir);
    try writeFingerprintWav(fixture.tmp.dir, "host/source.wav", 48_000, 0, 3.0, 1.0, false);
    try writeFingerprintWav(fixture.tmp.dir, "expected/variant.wav", 44_100, 0, 3.0, 0.6, false);
    // The compressed stand-in holds headerless PCM the core cannot parse.
    const wav = try fixture.tmp.dir.readFileAlloc(io, "expected/variant.wav", allocator, .limited(1 << 20));
    defer allocator.free(wav);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "host/variant.flac", .data = wav[44..] });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "host/junk.ogg", .data = "not audio" });
    try openFixture(&fixture);
    const folder = try fixture.path("host");
    defer allocator.free(folder);
    try search.indexFolder(allocator, 1, folder);
    const variant_id: i32 = @intCast((try db.inspectFile("variant.flac")).?.id);
    const junk_id: i32 = @intCast((try db.inspectFile("junk.ogg")).?.id);
    const source_id: i32 = @intCast((try db.inspectFile("source.wav")).?.id);

    // Without host decoding the core records compressed files as failures.
    const core = try acoustic.indexPending(allocator, 1, 0);
    try std.testing.expectEqual(@as(usize, 1), core.successful);
    try std.testing.expectEqual(@as(usize, 2), core.failed);
    var none = try host_audio.next(allocator, 1, 0);
    try std.testing.expect(none == null);

    // Enabling retries them; core refinement now leaves them to the host.
    try host_audio.setEnabled(true);
    const skipped = try acoustic.indexPending(allocator, 1, 1);
    try std.testing.expectEqual(@as(usize, 0), skipped.successful + skipped.failed);
    var first = (try host_audio.next(allocator, 1, 0)).?;
    defer first.deinit(allocator);
    try std.testing.expectEqual(junk_id, first.file_id);
    try std.testing.expect(first.needs.fingerprint and !first.needs.semantic);
    try host_audio.fail(allocator, junk_id, first.content_hash, first.needs, "UnsupportedFormat");
    var item = (try host_audio.next(allocator, 1, 0)).?;
    defer item.deinit(allocator);
    try std.testing.expectEqual(variant_id, item.file_id);
    try std.testing.expect(std.mem.endsWith(u8, item.path, "variant.flac"));

    const frames = (wav.len - 44) / 2;
    const pcm = try allocator.alloc(f32, frames);
    defer allocator.free(pcm);
    for (pcm, 0..) |*sample, i| sample.* = @as(f32, @floatFromInt(std.mem.readInt(i16, wav[44 + i * 2 ..][0..2], .little))) / 32768.0;

    // Short and overlong pushes report the declared-length mismatch.
    const short = try host_audio.Session.create(allocator, variant_id, item.content_hash, item.needs, frames + 1, 1, 44_100);
    try short.push(pcm);
    try std.testing.expectError(error.HostAudioLengthMismatch, short.finish(@import("cancellation.zig").currentGeneration()));
    short.destroy();
    const long = try host_audio.Session.create(allocator, variant_id, item.content_hash, item.needs, frames - 1, 1, 44_100);
    try std.testing.expectError(error.HostAudioLengthMismatch, long.push(pcm));
    long.destroy();

    const session = try host_audio.Session.create(allocator, variant_id, item.content_hash, item.needs, frames, 1, 44_100);
    defer session.destroy();
    var offset: usize = 0;
    while (offset < frames) : (offset += 1000) try session.push(pcm[offset..@min(frames, offset + 1000)]);
    const published = try session.finish(@import("cancellation.zig").currentGeneration());
    try std.testing.expect(published.fingerprint and !published.semantic);

    const expected_path = try fixture.path("expected/variant.wav");
    defer allocator.free(expected_path);
    const expected = try fingerprint.fromFile(allocator, io, expected_path);
    defer allocator.free(expected);
    const expected_blob = try fingerprint.serialize(allocator, expected);
    defer allocator.free(expected_blob);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    var stored = (try db.fingerprints.loadFingerprint(allocator, algorithm_id, variant_id)).?;
    defer stored.deinit(allocator);
    try std.testing.expectEqualSlices(u8, expected_blob, stored.landmarks);
    // The queue drained, so duplicate groups were rebuilt with the variant.
    try std.testing.expectEqual(@as(u32, 2), (try acoustic.groupInfo(allocator, source_id)).?.member_count);

    // Host failures persist across re-enabling; nothing is pending.
    try host_audio.setEnabled(true);
    none = try host_audio.next(allocator, 1, 0);
    try std.testing.expect(none == null);
}

test "idle library turns do not trigger per-file acoustic group rebuilds and bridge deletion splits families" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "lib-a", .default_dir);
    try fixture.tmp.dir.createDir(io, "lib-b", .default_dir);
    for (0..4) |i| {
        const rel = try std.fmt.allocPrint(allocator, "lib-a/a-{d}.wav", .{i});
        defer allocator.free(rel);
        try writeFingerprintWav(fixture.tmp.dir, rel, 16_000, 0, 1.0, 0.9, false);
    }
    for (0..8) |i| {
        const rel = try std.fmt.allocPrint(allocator, "lib-b/b-{d}.wav", .{i});
        defer allocator.free(rel);
        try writeFingerprintWav(fixture.tmp.dir, rel, 16_000, 0, 1.0, 0.85, i >= 4);
    }
    try openFixture(&fixture);
    const dir_a = try fixture.path("lib-a");
    defer allocator.free(dir_a);
    const dir_b = try fixture.path("lib-b");
    defer allocator.free(dir_b);
    try search.indexFolder(allocator, 1, dir_a);
    _ = try acoustic.indexPending(allocator, 1, 0);

    try search.indexFolder(allocator, 2, dir_b);
    const before = db.fingerprints.acousticGroupRebuildSerialForTests();
    for (0..8) |step| {
        const res_b = try acoustic.indexPending(allocator, 2, 1);
        try std.testing.expectEqual(@as(usize, 1), res_b.successful);
        const res_a = try acoustic.indexPending(allocator, 1, 1);
        try std.testing.expectEqual(@as(usize, 0), res_a.successful);
        if (step < 7) {
            try std.testing.expectEqual(before, db.fingerprints.acousticGroupRebuildSerialForTests());
        }
    }
    try std.testing.expectEqual(before +% 1, db.fingerprints.acousticGroupRebuildSerialForTests());

    const a0_id: i32 = @intCast((try db.inspectFile("a-0.wav")).?.id);
    const b0_id: i32 = @intCast((try db.inspectFile("b-0.wav")).?.id);
    const b4_id: i32 = @intCast((try db.inspectFile("b-4.wav")).?.id);
    const g_a0 = (try acoustic.groupInfo(allocator, a0_id)).?;
    const g_b0 = (try acoustic.groupInfo(allocator, b0_id)).?;
    const g_b4 = (try acoustic.groupInfo(allocator, b4_id)).?;
    try std.testing.expectEqual(@as(u32, 4), g_a0.member_count);
    try std.testing.expectEqual(@as(u32, 4), g_b0.member_count);
    try std.testing.expectEqual(@as(u32, 4), g_b4.member_count);
    try std.testing.expect(g_b0.group_id != g_b4.group_id);

    // Compare against an explicit full rebuild and verify bridge deletion splits families.
    try acoustic.rebuildGroups(allocator);
    const g_a0_full = (try acoustic.groupInfo(allocator, a0_id)).?;
    try std.testing.expectEqual(g_a0, g_a0_full);

    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    // Add a synthetic bridge edge between a0 and b4, rebuild, then delete the bridge and verify split.
    try db.fingerprints.replaceAcousticEdges(algorithm_id, b4_id, &.{.{ .other_file_id = a0_id, .score_ppm = 500_000, .aligned = 10 }});
    try std.testing.expect(try db.fingerprints.acousticGroupsDirty(algorithm_id));
    try std.testing.expect(try acoustic.rebuildGroupsIfDirty(allocator));
    const bridged = (try acoustic.groupInfo(allocator, b4_id)).?;
    try std.testing.expectEqual(g_a0.group_id, bridged.group_id);
    try db.fingerprints.replaceAcousticEdges(algorithm_id, b4_id, &.{});
    try std.testing.expect(try acoustic.rebuildGroupsIfDirty(allocator));
    const unbridged = (try acoustic.groupInfo(allocator, b4_id)).?;
    try std.testing.expect(unbridged.group_id != g_a0.group_id);
}

test "acoustic group rebuild handles terminal failure, reopen, and offline library flush" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "online", .default_dir);
    try fixture.tmp.dir.createDir(io, "offline", .default_dir);
    try writeFingerprintWav(fixture.tmp.dir, "online/a.wav", 16_000, 0, 1.0, 1.0, false);
    try writeFingerprintWav(fixture.tmp.dir, "online/b.wav", 16_000, 0, 1.0, 0.9, false);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "online/corrupt.wav", .data = "not a wav" });
    try writeFingerprintWav(fixture.tmp.dir, "offline/c.wav", 16_000, 0, 1.0, 1.0, false);

    try openFixture(&fixture);
    const online = try fixture.path("online");
    defer allocator.free(online);
    const offline = try fixture.path("offline");
    defer allocator.free(offline);
    try search.indexFolder(allocator, 1, online);
    try search.indexFolder(allocator, 2, offline);

    // Drain online folder (2 valid + 1 terminal failure) while offline still has 1 pending.
    const before = db.fingerprints.acousticGroupRebuildSerialForTests();
    _ = try acoustic.indexPending(allocator, 1, 1);
    _ = try acoustic.indexPending(allocator, 1, 1);
    const fail_step = try acoustic.indexPending(allocator, 1, 1);
    try std.testing.expectEqual(@as(usize, 1), fail_step.failed);
    // Offline library still pending -> groups remain dirty until explicit flush.
    try std.testing.expectEqual(before, db.fingerprints.acousticGroupRebuildSerialForTests());
    const a_id: i32 = @intCast((try db.inspectFile("a.wav")).?.id);
    try std.testing.expect((try acoustic.groupInfo(allocator, a_id)) == null);

    // Reopen preserves dirty flag; explicit flush makes online groups visible.
    db.close();
    try openFixture(&fixture);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_acoustic_flush_groups_v1());
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_acoustic_flush_groups_v1());
    try std.testing.expectEqual(@as(u32, 2), (try acoustic.groupInfo(allocator, a_id)).?.member_count);
}

test "searchByFileId reuses stored fingerprint and embedding without reading audio and falls back when unanalyzed" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "byid", .default_dir);
    try writeFingerprintWav(fixture.tmp.dir, "byid/source.wav", 48_000, 0, 2.0, 1.0, false);
    try writeFingerprintWav(fixture.tmp.dir, "byid/variant.wav", 44_100, 0, 2.0, 0.5, false);
    try writeFingerprintWav(fixture.tmp.dir, "byid/semantic_only.wav", 48_000, 0, 2.0, 1.0, true);
    try openFixture(&fixture);
    const dir = try fixture.path("byid");
    defer allocator.free(dir);
    try search.indexFolder(allocator, 1, dir);

    const src_info = (try db.inspectFile("source.wav")).?;
    const var_info = (try db.inspectFile("variant.wav")).?;
    const sem_info = (try db.inspectFile("semantic_only.wav")).?;
    const src_id: i32 = @intCast(src_info.id);
    const var_id: i32 = @intCast(var_info.id);
    const sem_id: i32 = @intCast(sem_info.id);

    // Unanalyzed file returns WS_EXAMPLE_NOT_ANALYZED (-3).
    var abi_out = std.mem.zeroes([8]main_c.WSExampleResult);
    for (&abi_out) |*item| item.struct_size = @sizeOf(main_c.WSExampleResult);
    try std.testing.expectEqual(@as(c_int, -3), main_c.ws_search_by_example_id_v1(null, src_id, 1, &abi_out, abi_out.len));

    // Embedding-only reuse works even before fingerprinting.
    _ = try db.embeddings.setSemanticModel("test/byid", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, src_id, src_info.content_hash, &.{ 1, 0 });
    try db.embeddings.upsertSemanticEmbedding(allocator, sem_id, sem_info.content_hash, &.{ 0.99, 0.141 });
    const emb_only_count = main_c.ws_search_by_example_id_v1(null, src_id, 1, &abi_out, abi_out.len);
    try std.testing.expect(emb_only_count >= 2);

    // Fingerprint + embedding reuse matches fresh searchPath and works even after source file is removed (offline).
    _ = try acoustic.indexPending(allocator, 1, 0);
    const src_path = try fixture.path("byid/source.wav");
    defer allocator.free(src_path);
    const fresh = try acoustic.searchPath(allocator, src_path, 1, 8);
    defer allocator.free(fresh);
    // Delete the source file on disk to prove zero audio reads.
    try fixture.tmp.dir.deleteFile(io, "byid/source.wav");
    const reused = (try acoustic.searchByFileId(allocator, src_id, 1, 8)).?;
    defer allocator.free(reused);
    try std.testing.expect(reused.len >= 3);
    try std.testing.expectEqual(src_id, reused[0].candidate.file_id);
    try std.testing.expectEqual(var_id, reused[1].candidate.file_id);
    try std.testing.expectEqual(fresh[0].fingerprint_score_ppm, reused[0].fingerprint_score_ppm);
    try std.testing.expectEqual(fresh[1].fingerprint_score_ppm, reused[1].fingerprint_score_ppm);
}

test "searchPcm matches searchPath on multi-window resampled audio and shares CLAP window contract" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "pcm-parity", .default_dir);
    try writeFingerprintWav(fixture.tmp.dir, "pcm-parity/multi.wav", 44_100, 0, 11.0, 0.8, false);
    const wav = try fixture.tmp.dir.readFileAlloc(io, "pcm-parity/multi.wav", allocator, .limited(4 << 20));
    defer allocator.free(wav);
    const frames = (wav.len - 44) / 2;
    const pcm = try allocator.alloc(f32, frames);
    defer allocator.free(pcm);
    for (pcm, 0..) |*s, i| s.* = @as(f32, @floatFromInt(std.mem.readInt(i16, wav[44 + i * 2 ..][0..2], .little))) / 32768.0;

    try openFixture(&fixture);
    const dir = try fixture.path("pcm-parity");
    defer allocator.free(dir);
    try search.indexFolder(allocator, 1, dir);
    _ = try acoustic.indexPending(allocator, 1, 0);

    const wav_path = try fixture.path("pcm-parity/multi.wav");
    defer allocator.free(wav_path);
    const by_path = try acoustic.searchPath(allocator, wav_path, 1, 8);
    defer allocator.free(by_path);
    const by_pcm = try acoustic.searchPcm(allocator, pcm, frames, 1, 44_100, 1, 8);
    defer allocator.free(by_pcm);
    try std.testing.expectEqual(by_path.len, by_pcm.len);
    try std.testing.expectEqual(by_path[0].candidate.file_id, by_pcm[0].candidate.file_id);
    try std.testing.expectEqual(by_path[0].fingerprint_score_ppm, by_pcm[0].fingerprint_score_ppm);
    try std.testing.expectEqual(by_path[0].group_id, by_pcm[0].group_id);

    // Verify CLAP window reader from PcmStream matches WAV WindowReader byte-for-byte.
    var file_reader = try clap_audio.WindowReader.initFile(allocator, io, wav_path);
    defer file_reader.deinit();
    var pcm_stream = try clap_audio.PcmStream.init(allocator, frames, 1, 44_100, false, true);
    defer pcm_stream.deinit();
    try pcm_stream.push(pcm);
    var pcm_reader = try pcm_stream.windowReader();
    const w_file = try allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
    defer allocator.free(w_file);
    const w_pcm = try allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
    defer allocator.free(w_pcm);
    var windows_compared: usize = 0;
    while (try file_reader.next(w_file)) {
        try std.testing.expect(try pcm_reader.next(w_pcm));
        try std.testing.expectEqualSlices(f32, w_file, w_pcm);
        windows_compared += 1;
    }
    try std.testing.expect(!(try pcm_reader.next(w_pcm)));
    try std.testing.expect(windows_compared >= 2);
}

test "text search diversifies reliable acoustic family variants while keeping exact hits and all takes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "family-div", .default_dir);
    // 3 near-identical takes of family A (named alphabetically early so they rank first).
    try writeFingerprintWav(fixture.tmp.dir, "family-div/aa_door_slam_01.wav", 16_000, 0, 1.5, 1.0, false);
    try writeFingerprintWav(fixture.tmp.dir, "family-div/aa_door_slam_02.wav", 16_000, 0, 1.5, 0.8, false);
    try writeFingerprintWav(fixture.tmp.dir, "family-div/aa_door_slam_03.wav", 16_000, 0, 1.5, 0.6, false);
    // 1 distinct door slam recording (alphabetically later).
    try writeFingerprintWav(fixture.tmp.dir, "family-div/zz_door_slam_other.wav", 16_000, 0, 1.5, 1.0, true);
    try openFixture(&fixture);
    const dir = try fixture.path("family-div");
    defer allocator.free(dir);
    try search.indexFolder(allocator, 1, dir);
    _ = try acoustic.indexPending(allocator, 1, 0);

    var rows: [8]main_c.WSResult = undefined;
    const count = try search.search(allocator, "door slam", 1, &rows, rows.len);
    try std.testing.expectEqual(@as(usize, 4), count);
    // Top 2 results must show BOTH distinct families before the duplicate takes.
    try std.testing.expectEqualStrings("aa_door_slam_01.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqualStrings("zz_door_slam_other.wav", std.mem.sliceTo(&rows[1].name, 0));
    // Secondary takes remain accessible right after in deterministic order.
    try std.testing.expectEqualStrings("aa_door_slam_02.wav", std.mem.sliceTo(&rows[2].name, 0));
    try std.testing.expectEqualStrings("aa_door_slam_03.wav", std.mem.sliceTo(&rows[3].name, 0));

    // Exact filename hit stays rank 0 even if it's a secondary take.
    const exact_count = try search.search(allocator, "aa_door_slam_02.wav", 1, &rows, rows.len);
    try std.testing.expectEqual(@as(usize, 1), exact_count);
    try std.testing.expectEqualStrings("aa_door_slam_02.wav", std.mem.sliceTo(&rows[0].name, 0));
}

test "CoreSharedDecoder produces byte-identical landmarks and CLAP windows in one file open" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "shared-decode", .default_dir);
    try writeFingerprintWav(fixture.tmp.dir, "shared-decode/clip.wav", 44_100, 0, 11.0, 0.75, false);
    const wav_path = try fixture.path("shared-decode/clip.wav");
    defer allocator.free(wav_path);

    const expected_lm = try fingerprint.fromFile(allocator, io, wav_path);
    defer allocator.free(expected_lm);
    const expected_blob = try fingerprint.serialize(allocator, expected_lm);
    defer allocator.free(expected_blob);

    var shared = try clap_audio.CoreSharedDecoder.initFile(allocator, io, wav_path, true, true);
    defer shared.deinit();
    var analyzer = fingerprint.Analyzer.init(allocator);
    defer analyzer.deinit();
    var fp_buf: [4096]f32 = undefined;
    while (try shared.step()) {
        while (true) {
            const n = try shared.stream.nextFingerprint(&fp_buf);
            if (n == 0) break;
            try analyzer.push(fp_buf[0..n]);
        }
    }
    const actual_lm = try analyzer.finish();
    defer allocator.free(actual_lm);
    const actual_blob = try fingerprint.serialize(allocator, actual_lm);
    defer allocator.free(actual_blob);
    try std.testing.expectEqualSlices(u8, expected_blob, actual_blob);

    var file_reader = try clap_audio.WindowReader.initFile(allocator, io, wav_path);
    defer file_reader.deinit();
    var shared_reader = try shared.stream.windowReader();
    const w_expected = try allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
    defer allocator.free(w_expected);
    const w_actual = try allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
    defer allocator.free(w_actual);
    var windows_seen: usize = 0;
    while (try file_reader.next(w_expected)) {
        try std.testing.expect(try shared_reader.next(w_actual));
        try std.testing.expectEqualSlices(f32, w_expected, w_actual);
        windows_seen += 1;
    }
    try std.testing.expect(!(try shared_reader.next(w_actual)));
    try std.testing.expect(windows_seen >= 2);
}

comptime {
    _ = @import("acoustic_acceptance.zig");
}
