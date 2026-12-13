//! Waveforms tests, split from tests.zig.
const std = @import("std");
const db = @import("db.zig");
const audio = @import("audio.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const waveform = @import("waveform.zig");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const Fixture = support.Fixture;
const writeWav = support.writeWav;
const writeFingerprintWav = support.writeFingerprintWav;
const openFixture = support.openFixture;
const rawExec = support.rawExec;

test "expired waveform claim is reclaimed before cursor advances" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/claim-a.wav", .relative_path = "claim-a.wav", .name = "claim-a.wav", .search_text = "claim a wav", .duration_ms = 1, .content_hash = 1, .file_size = 10, .mtime_ns = 10 },
        .{ .path = "/claim-b.wav", .relative_path = "claim-b.wav", .name = "claim-b.wav", .search_text = "claim b wav", .duration_ms = 1, .content_hash = 2, .file_size = 20, .mtime_ns = 20 },
    };
    try db.applyFolderIndex(11, &files);
    var first = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    first.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&first));
    db.close();
    try rawExec(fixture.db_path, "UPDATE waveform_cache_state SET waveform_claim_until_ns=0 WHERE singleton=1;");
    try openFixture(&fixture);
    var reclaimed = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    reclaimed.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&reclaimed));
    try std.testing.expectEqual(first.file_id, reclaimed.file_id);
    try std.testing.expect(reclaimed.claim_token != first.claim_token);
}

test "waveform extraction streams long WAV sample data" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeFingerprintWav(fixture.tmp.dir, "long.wav", 48_000, 0, 60.0, 0.5, false);
    const path = try fixture.path("long.wav");
    defer allocator.free(path);
    var points: [256]f32 = undefined;
    try audio.waveform(path, &points, points.len);
    for (points) |point| try std.testing.expect(std.math.isFinite(point) and point >= 0 and point <= 1);
}

test "waveform cache is regenerated when requested resolution changes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.tmp.dir.createDir(io, "sounds", .default_dir);
    try writeWav(fixture.tmp.dir, "sounds/Wave.wav", 100, 7);
    try openFixture(&fixture);
    const sounds = try fixture.path("sounds");
    defer allocator.free(sounds);
    const file_path = try fixture.path("sounds/Wave.wav");
    defer allocator.free(file_path);
    try search.indexFolder(allocator, 5, sounds);
    try db.waveforms.saveWaveform(file_path, &.{ 0.1, 0.2 });

    const path_z = try allocator.dupeSentinel(u8, file_path, 0);
    defer allocator.free(path_z);
    var output: [3]f32 = undefined;
    try std.testing.expectEqual(@as(c_int, 0), main_c.superseded.ws_waveform(path_z, &output, output.len));
    const cached = (try db.waveforms.getWaveform(allocator, file_path)).?;
    defer allocator.free(cached);
    try std.testing.expectEqual(@as(usize, output.len), cached.len);

    const identity = (try db.waveforms.legacyWaveformIdentity(file_path)).?;
    const changed = [_]db.ScannedFile{.{
        .path = file_path,
        .relative_path = "Wave.wav",
        .name = "Wave.wav",
        .search_text = "wave wav",
        .duration_ms = 2,
        .content_hash = identity.content_hash + 1,
        .file_size = identity.file_size,
        .mtime_ns = identity.mtime_ns,
    }};
    try db.applyFolderIndex(5, &changed);
    try std.testing.expect(!try db.waveforms.saveWaveformIfIdentity(file_path, identity, &output));
    try std.testing.expect((try db.waveforms.getWaveform(allocator, file_path)) == null);
}

test "opaque waveform analysis cache is bounded and round trips through C ABI" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{
        .path = "/cache/peaks.wav",
        .relative_path = "peaks.wav",
        .name = "peaks.wav",
        .search_text = "peaks wav",
        .duration_ms = 1,
        .content_hash = 7,
        .file_size = 9,
        .mtime_ns = 11,
    }};
    try db.applyFolderIndex(12, &files);
    const path_z = try allocator.dupeSentinel(u8, files[0].path, 0);
    defer allocator.free(path_z);
    const blob = "WSW2-min-max-pyramid";
    try std.testing.expectEqual(@as(c_int, 0), main_c.superseded.ws_waveform_cache_store(path_z.ptr, blob.ptr, blob.len));
    try std.testing.expectEqual(@as(i64, blob.len), main_c.superseded.ws_waveform_cache_size(path_z.ptr));
    var output: [64]u8 = undefined;
    const loaded = main_c.superseded.ws_waveform_cache_load(path_z.ptr, &output, output.len);
    try std.testing.expectEqual(@as(c_int, blob.len), loaded);
    try std.testing.expectEqualSlices(u8, blob, output[0..@intCast(loaded)]);
    try std.testing.expectEqual(@as(c_int, -1), main_c.superseded.ws_waveform_cache_load(path_z.ptr, &output, 2));
    try std.testing.expectEqual(@as(c_int, -1), main_c.superseded.ws_waveform_cache_store(path_z.ptr, null, 1));
    const changed = [_]db.ScannedFile{.{
        .path = files[0].path,
        .relative_path = files[0].relative_path,
        .name = files[0].name,
        .search_text = files[0].search_text,
        .duration_ms = 2,
        .content_hash = 8,
        .file_size = 10,
        .mtime_ns = 12,
    }};
    try db.applyFolderIndex(12, &changed);
    try std.testing.expectEqual(@as(i64, 0), main_c.superseded.ws_waveform_cache_size(path_z.ptr));
}

test "portable streaming waveform analyzer is chunk and layout invariant" {
    const frames: usize = 4097;
    const left = try allocator.alloc(f32, frames);
    defer allocator.free(left);
    const right = try allocator.alloc(f32, frames);
    defer allocator.free(right);
    const interleaved = try allocator.alloc(f32, frames * 2);
    defer allocator.free(interleaved);
    for (0..frames) |index| {
        left[index] = @as(f32, @floatFromInt(@as(i32, @intCast(index % 257)) - 128)) / 128;
        right[index] = @as(f32, @floatFromInt(@as(i32, @intCast(index % 113)) - 56)) / 64;
        interleaved[index * 2] = left[index];
        interleaved[index * 2 + 1] = right[index];
    }
    left[1023] = std.math.nan(f32);
    interleaved[1023 * 2] = std.math.nan(f32);

    const config = main_c.WSWaveformAnalyzerConfig{
        .struct_size = @sizeOf(main_c.WSWaveformAnalyzerConfig),
        .version = waveform.types.WS_WAVEFORM_ANALYZER_ABI_VERSION,
        .purpose = waveform.PURPOSE_DETAILED,
        .flags = waveform.FLAG_LOUDNESS,
        .backend = waveform.BACKEND_PORTABLE,
        .reserved0 = 0,
        .sample_rate = 48_000,
        .total_frames = frames,
        .channel_count = 2,
        .reserved1 = 0,
        .source_file_size = 123,
        .source_mtime_ns = 456,
        .source_content_hash = 789,
        .reserved = .{ 0, 0 },
    };
    const planar_analyzer = try waveform.Analyzer.create(allocator, config);
    defer planar_analyzer.deinit();
    var offset: usize = 0;
    const chunk_sizes = [_]usize{ 1, 7, 1024, 3065 };
    for (chunk_sizes) |chunk| {
        var planes = [_]?[*]const f32{ left.ptr + offset, right.ptr + offset };
        try planar_analyzer.push(.{
            .struct_size = @sizeOf(main_c.WSWaveformPCMBuffer),
            .version = waveform.types.WS_WAVEFORM_PCM_BUFFER_VERSION,
            .layout = waveform.LAYOUT_PLANAR,
            .channel_count = 2,
            .frame_count = chunk,
            .interleaved = null,
            .planes = planes[0..].ptr,
            .reserved = .{ 0, 0 },
        });
        offset += chunk;
    }
    const planar = try planar_analyzer.finish();
    defer planar.deinit();

    const interleaved_analyzer = try waveform.Analyzer.create(allocator, config);
    defer interleaved_analyzer.deinit();
    try interleaved_analyzer.push(.{
        .struct_size = @sizeOf(main_c.WSWaveformPCMBuffer),
        .version = waveform.types.WS_WAVEFORM_PCM_BUFFER_VERSION,
        .layout = waveform.LAYOUT_INTERLEAVED,
        .channel_count = 2,
        .frame_count = frames,
        .interleaved = interleaved.ptr,
        .planes = null,
        .reserved = .{ 0, 0 },
    });
    const interleaved_result = try interleaved_analyzer.finish();
    defer interleaved_result.deinit();

    try std.testing.expectEqual(@as(usize, 4), planar.levels.len);
    try std.testing.expectEqual(@as(usize, 512), planar.levels[0].bucket_count);
    try std.testing.expectEqual(@as(usize, 4096), planar.levels[3].bucket_count);
    for (planar.levels, interleaved_result.levels) |a, b| try std.testing.expectEqualSlices(i8, a.codes, b.codes);
    try std.testing.expectApproxEqAbs(planar.integrated_lufs.?, interleaved_result.integrated_lufs.?, 0.000_000_001);
    try std.testing.expectApproxEqAbs(planar.sample_peak_dbfs.?, interleaved_result.sample_peak_dbfs.?, 0.000_000_001);
}

test "portable waveform WVT3 codec round trips and rejects corruption" {
    const peaks = [_]main_c.WSWaveformPeak{
        .{ .minimum = -1, .maximum = 0.5 },
        .{ .minimum = -0.25, .maximum = 0.75 },
        .{ .minimum = -0.5, .maximum = 1 },
        .{ .minimum = 0, .maximum = 0 },
    };
    var info = std.mem.zeroes(main_c.WSWaveformResultInfo);
    info.struct_size = @sizeOf(main_c.WSWaveformResultInfo);
    info.version = waveform.types.WS_WAVEFORM_RESULT_INFO_VERSION;
    info.purpose = waveform.PURPOSE_DETAILED;
    info.resolved_backend = waveform.BACKEND_PORTABLE;
    info.flags = waveform.RESULT_LOUDNESS_COMPLETE | waveform.RESULT_LUFS_VALID | waveform.RESULT_SAMPLE_PEAK_VALID;
    info.level_count = 1;
    info.level_bucket_counts[0] = 2;
    info.sample_rate = 48_000;
    info.frame_count = 2;
    info.source_channel_count = 2;
    info.rendered_channel_count = 2;
    info.source_file_size = 100;
    info.source_mtime_ns = 200;
    info.source_content_hash = 300;
    info.integrated_lufs = -18.25;
    info.sample_peak_dbfs = -1;
    const result = try waveform.resultFromHost(allocator, info, &peaks);
    defer result.deinit();
    const size = try waveform.serializedSize(result, waveform.TIER_DETAILED);
    const bytes = try allocator.alloc(u8, size);
    defer allocator.free(bytes);
    _ = try waveform.serialize(result, waveform.TIER_DETAILED, bytes);
    try std.testing.expectEqualSlices(u8, &.{ 129, 111, 160, 120, 145, 127, 0, 0 }, bytes[88..96]);
    const decoded = try waveform.deserialize(allocator, bytes);
    defer decoded.deinit();
    const bytes_again = try allocator.alloc(u8, size);
    defer allocator.free(bytes_again);
    _ = try waveform.serialize(decoded, waveform.TIER_DETAILED, bytes_again);
    try std.testing.expectEqualSlices(u8, bytes, bytes_again);

    std.mem.writeInt(u64, bytes[44..52], @bitCast(@as(f64, 7_999)), .little);
    std.mem.writeInt(u64, bytes[bytes.len - 8 ..][0..8], waveform.checksum64(bytes[0 .. bytes.len - 8]), .little);
    try std.testing.expectError(error.CorruptWvt3, waveform.deserialize(allocator, bytes));
    _ = try waveform.serialize(result, waveform.TIER_DETAILED, bytes);
    bytes[24] ^= 1;
    try std.testing.expectError(error.CorruptWvt3, waveform.deserialize(allocator, bytes));

    var invalid_info = info;
    invalid_info.frame_count = std.math.maxInt(u64);
    try std.testing.expectError(error.InvalidArgument, waveform.resultFromHost(allocator, invalid_info, &peaks));
    invalid_info = info;
    invalid_info.sample_rate = 7_999;
    try std.testing.expectError(error.InvalidArgument, waveform.resultFromHost(allocator, invalid_info, &peaks));
}

test "streaming waveform analyzer validates lifecycle and cancellation" {
    var config = std.mem.zeroes(main_c.WSWaveformAnalyzerConfig);
    config.struct_size = @sizeOf(main_c.WSWaveformAnalyzerConfig);
    config.version = waveform.types.WS_WAVEFORM_ANALYZER_ABI_VERSION;
    config.purpose = waveform.PURPOSE_UNIVERSAL;
    config.backend = waveform.BACKEND_PORTABLE;
    config.sample_rate = 48_000;
    config.total_frames = 4;
    config.channel_count = 1;
    config.source_file_size = 1;
    config.source_mtime_ns = 1;
    const analyzer = try waveform.Analyzer.create(allocator, config);
    defer analyzer.deinit();
    try std.testing.expectError(error.FrameCountMismatch, analyzer.finish());
    analyzer.cancel();
    const samples = [_]f32{ 0, 1, -1, 0 };
    var planes = [_]?[*]const f32{samples[0..].ptr};
    try std.testing.expectError(error.Cancelled, analyzer.push(.{
        .struct_size = @sizeOf(main_c.WSWaveformPCMBuffer),
        .version = waveform.types.WS_WAVEFORM_PCM_BUFFER_VERSION,
        .layout = waveform.LAYOUT_PLANAR,
        .channel_count = 1,
        .frame_count = samples.len,
        .interleaved = null,
        .planes = planes[0..].ptr,
        .reserved = .{ 0, 0 },
    }));
    config.version = 99;
    try std.testing.expectError(error.UnsupportedVersion, waveform.Analyzer.create(allocator, config));
    config.version = waveform.types.WS_WAVEFORM_ANALYZER_ABI_VERSION;
    config.flags = waveform.FLAG_LOUDNESS;
    config.sample_rate = 7_999;
    try std.testing.expectError(error.InvalidArgument, waveform.Analyzer.create(allocator, config));
}

test "clearing waveform cache preserves the index and reopens pending work" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{
        .{ .path = "/cache/clear.wav", .relative_path = "clear.wav", .name = "clear.wav", .search_text = "clear wav", .duration_ms = 1, .content_hash = 17, .file_size = 19, .mtime_ns = 23 },
        .{ .path = "/cache/retry.wav", .relative_path = "retry.wav", .name = "retry.wav", .search_text = "retry wav", .duration_ms = 1, .content_hash = 18, .file_size = 20, .mtime_ns = 24 },
    };
    try db.applyFolderIndex(2, &files);
    const id: i32 = @intCast((try db.inspectFile("clear.wav")).?.id);
    const retry_id: i32 = @intCast((try db.inspectFile("retry.wav")).?.id);
    var claim = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    claim.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&claim));
    try db.waveforms.saveWaveform(files[0].path, &.{ 0.25, -0.25 });
    try db.waveforms.saveWaveformCacheBlob(files[0].path, "legacy-analysis");
    try db.waveforms.storeWaveformTiers(id, 17, 19, 23, 3, "universal", "detailed");
    try db.waveforms.recordWaveformFailure(retry_id, 18, 20, 24, null, true, "decode failure");
    const before = try db.waveforms.waveformCacheStatus();
    try std.testing.expectEqual(@as(i64, 1), before.universal_count);
    try std.testing.expectEqual(@as(i64, 1), before.failed_count);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_cache_clear());
    const after = try db.waveforms.waveformCacheStatus();
    try std.testing.expectEqual(@as(i64, 0), after.universal_bytes);
    try std.testing.expectEqual(@as(i64, 0), after.detailed_bytes);
    try std.testing.expectEqual(@as(i64, 0), after.failed_count);
    try std.testing.expectEqual(@as(i64, 2), after.pending_count);
    try std.testing.expectEqual(before.detailed_budget_bytes, after.detailed_budget_bytes);
    try std.testing.expectEqual(@as(c_int, 2), main_c.ws_folder_count(2));
    try std.testing.expect(!(try db.inspectFile("clear.wav")).?.has_waveform);
    try std.testing.expectEqual(@as(?usize, null), try db.waveforms.waveformCacheBlobSize(files[0].path, 1024));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_waveform_work_renew(claim.file_id, claim.claim_token));
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&claim));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_work_release(claim.file_id, claim.claim_token));
    var results: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(c_int, 1), main_c.superseded.ws_search("clear", 2, &results, 4));
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "schema v10 waveform tiers store atomically enforce identity and evict detailed LRU" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{
        .path = "/cache/tier.wav",
        .relative_path = "tier.wav",
        .name = "tier.wav",
        .search_text = "tier wav",
        .duration_ms = 1,
        .content_hash = 17,
        .file_size = 19,
        .mtime_ns = 23,
    }};
    try db.applyFolderIndex(2, &files);
    const file_id: c_int = @intCast((try db.inspectFile("tier.wav")).?.id);
    var claim = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    claim.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&claim));
    try std.testing.expectEqual(file_id, claim.file_id);
    try std.testing.expect(claim.claim_token != 0);
    var work = std.mem.zeroes(main_c.WSWaveformWorkItem);
    work.struct_size = @sizeOf(main_c.WSWaveformWorkItem);
    try std.testing.expectEqual(@as(c_int, 0), main_c.superseded.ws_waveform_work_claim(&work));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_work_renew(file_id, claim.claim_token));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_work_release(file_id, claim.claim_token));
    const first_token = claim.claim_token;
    claim.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&claim));
    try std.testing.expect(claim.claim_token != first_token);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_waveform_work_release(file_id, first_token));
    try std.testing.expectEqual(@as(c_int, 0), main_c.superseded.ws_waveform_work_claim(&work));

    const universal = "mu8-universal";
    const detailed = "mu8-detailed-4096";
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_tiers_store(file_id, 17, 19, 23, 3, universal.ptr, universal.len, detailed.ptr, detailed.len));
    try std.testing.expectEqual(@as(i64, universal.len), main_c.ws_waveform_tier_size(file_id, main_c.WS_WAVEFORM_TIER_UNIVERSAL));
    try std.testing.expectEqual(@as(i64, detailed.len), main_c.ws_waveform_tier_size(file_id, main_c.WS_WAVEFORM_TIER_DETAILED));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_waveform_work_fail_v2(file_id, 17, 19, 23, claim.claim_token, 1, "late failure"));
    var output: [64]u8 = undefined;
    const loaded = main_c.ws_waveform_tier_load(file_id, main_c.WS_WAVEFORM_TIER_DETAILED, &output, output.len);
    try std.testing.expectEqual(@as(c_int, detailed.len), loaded);
    try std.testing.expectEqualSlices(u8, detailed, output[0..@intCast(loaded)]);

    var status = std.mem.zeroes(main_c.WSWaveformCacheStatus);
    status.struct_size = @sizeOf(main_c.WSWaveformCacheStatus);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_cache_status(&status));
    try std.testing.expectEqual(@as(i64, 1), status.universal_count);
    try std.testing.expectEqual(@as(i64, 1), status.detailed_count);
    try std.testing.expectEqual(@as(i64, 0), status.failed_count);
    try std.testing.expectEqual(@as(c_int, 0), main_c.superseded.ws_waveform_work_claim(&work));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_work_pending());
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_waveform_cache_set_detailed_budget(512 * 1024 * 1024 + 1));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_waveform_cache_set_detailed_budget(0));
    try std.testing.expectEqual(@as(i64, 0), main_c.ws_waveform_tier_size(file_id, main_c.WS_WAVEFORM_TIER_DETAILED));
    try std.testing.expectEqual(@as(i64, universal.len), main_c.ws_waveform_tier_size(file_id, main_c.WS_WAVEFORM_TIER_UNIVERSAL));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_waveform_tiers_store(file_id, 999, 19, 23, 3, universal.ptr, universal.len, null, 0));
    try std.testing.expectError(error.StaleWaveformIdentity, db.waveforms.recordWaveformFailure(file_id, 17, 999, 23, null, false, "stale"));
}

test "waveform eviction batches more than 256 details while preserving universals" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.insertSyntheticBenchmarkFiles(520);
    for (0..520) |i| try db.waveforms.storeWaveformTiers(@intCast(i + 1), @intCast(i + 1), @intCast(1000 + i % 1000000), @intCast(i), 3, "u", "dddd");
    try db.waveforms.setWaveformDetailedBudget(0);
    const status = try db.waveforms.waveformCacheStatus();
    try std.testing.expectEqual(@as(i64, 520), status.universal_count);
    try std.testing.expectEqual(@as(i64, 0), status.detailed_count);
    try std.testing.expectEqual(@as(i64, 0), status.detailed_bytes);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "multichannel loudness respects explicit speaker channel mask, unknown layout, and LFE peaks" {
    const clap_audio = @import("clap_audio.zig");
    const sample_rate: f64 = 48_000;
    const frames: usize = 48_000; // 1.0 s (> 400 ms gating block)
    const channels: u32 = 6;
    const pcm = try allocator.alloc(f32, frames * channels);
    defer allocator.free(pcm);
    @memset(pcm, 0);
    // Put a 1 kHz sine exclusively in channel index 3 (4th channel).
    for (0..frames) |f| {
        const t = @as(f64, @floatFromInt(f)) / sample_rate;
        pcm[f * channels + 3] = @floatCast(0.5 * @sin(2.0 * std.math.pi * 1000.0 * t));
    }

    const mask_51 = waveform.SPEAKER_FRONT_LEFT | waveform.SPEAKER_FRONT_RIGHT | waveform.SPEAKER_FRONT_CENTER |
        waveform.SPEAKER_LOW_FREQUENCY | waveform.SPEAKER_BACK_LEFT | waveform.SPEAKER_BACK_RIGHT;

    // 1. Explicit 5.1 mask: channel 3 is LFE -> excluded from integrated loudness, peak still preserved.
    var cfg_lfe = std.mem.zeroes(@import("types.zig").WSWaveformAnalyzerConfig);
    cfg_lfe.struct_size = @sizeOf(@import("types.zig").WSWaveformAnalyzerConfig);
    cfg_lfe.version = @import("types.zig").WS_WAVEFORM_ANALYZER_ABI_VERSION;
    cfg_lfe.purpose = waveform.PURPOSE_UNIVERSAL;
    cfg_lfe.flags = waveform.FLAG_LOUDNESS | waveform.FLAG_CHANNEL_MASK;
    cfg_lfe.sample_rate = sample_rate;
    cfg_lfe.total_frames = frames;
    cfg_lfe.channel_count = channels;
    cfg_lfe.reserved[0] = mask_51;
    const a_lfe = try waveform.Analyzer.create(allocator, cfg_lfe);
    defer a_lfe.deinit();
    var buf = std.mem.zeroes(@import("types.zig").WSWaveformPCMBuffer);
    buf.struct_size = @sizeOf(@import("types.zig").WSWaveformPCMBuffer);
    buf.version = @import("types.zig").WS_WAVEFORM_PCM_BUFFER_VERSION;
    buf.layout = waveform.LAYOUT_INTERLEAVED;
    buf.channel_count = channels;
    var off: usize = 0;
    while (off < frames) {
        const n = @min(@as(usize, 16_384), frames - off);
        buf.frame_count = n;
        buf.interleaved = pcm[off * channels ..].ptr;
        try a_lfe.push(buf);
        off += n;
    }
    const r_lfe = try a_lfe.finish();
    defer r_lfe.deinit();
    // Isolated LFE has no gated loudness, yet retains its ~-6 dBFS sample peak.
    try std.testing.expect(r_lfe.integrated_lufs == null);
    try std.testing.expect(r_lfe.sample_peak_dbfs != null and r_lfe.sample_peak_dbfs.? > -6.5 and r_lfe.sample_peak_dbfs.? < -5.5);

    // 2. Explicit UNKNOWN_LAYOUT: 6 independent mics -> channel 3 IS weighted 1.0 and produces valid LUFS.
    var cfg_unknown = cfg_lfe;
    cfg_unknown.flags = waveform.FLAG_LOUDNESS | waveform.FLAG_UNKNOWN_LAYOUT;
    cfg_unknown.reserved[0] = 0;
    const a_unk = try waveform.Analyzer.create(allocator, cfg_unknown);
    defer a_unk.deinit();
    off = 0;
    while (off < frames) {
        const n = @min(@as(usize, 16_384), frames - off);
        buf.frame_count = n;
        buf.interleaved = pcm[off * channels ..].ptr;
        try a_unk.push(buf);
        off += n;
    }
    const r_unk = try a_unk.finish();
    defer r_unk.deinit();
    try std.testing.expect(r_unk.integrated_lufs != null and r_unk.integrated_lufs.? > -12.0 and r_unk.integrated_lufs.? < -6.0);

    // 3. Invalid mask popcount mismatch is rejected.
    var cfg_bad = cfg_lfe;
    cfg_bad.reserved[0] = waveform.SPEAKER_FRONT_LEFT | waveform.SPEAKER_FRONT_RIGHT;
    try std.testing.expectError(error.InvalidArgument, waveform.Analyzer.create(allocator, cfg_bad));

    // 4. Opposite-polarity stereo cancellation diagnostic.
    var stereo: [256 * 2]f32 = undefined;
    for (0..256) |i| {
        const v: f32 = @floatCast(0.5 * @sin(0.1 * @as(f64, @floatFromInt(i))));
        stereo[i * 2] = v;
        stereo[i * 2 + 1] = -v;
    }
    try std.testing.expect(clap_audio.hasPolarityCancellation(&stereo, 2));
    for (0..256) |i| stereo[i * 2 + 1] = stereo[i * 2];
    try std.testing.expect(!clap_audio.hasPolarityCancellation(&stereo, 2));
}
