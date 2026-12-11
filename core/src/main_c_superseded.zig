//! ABI-1 entry points the maintained hosts no longer call. They stay exported
//! and unchanged for C API compatibility (`legacy_abi_test.c` links them) and
//! are removed together at the next `WS_ABI_VERSION`; see
//! documentation/C_API.md#superseded-entry-points. Code that only these
//! functions use belongs here too, so `main_c.zig` shows the maintained surface.
const std = @import("std");
const main_c = @import("main_c.zig");
const db = @import("db.zig");
const audio = @import("audio.zig");
const types = @import("types.zig");

const allocator = std.heap.c_allocator;
const setLastError = main_c.setLastError;
const setLastErrorMessage = main_c.setLastErrorMessage;
const WSResult = types.WSResult;
const WSExampleResult = types.WSExampleResult;
const WSWaveformWorkItem = types.WSWaveformWorkItem;

// Marked `WS_SUPERSEDED` in wavesearch.h; each forwards to the behavior its
// replacement exposes with cancellation, claim tokens or index modes.

pub export fn ws_index_folder(folder_id: c_int, path: ?[*:0]const u8) c_int {
    return main_c.indexFolderExtended(folder_id, path, 0);
}

pub export fn ws_search(query: ?[*:0]const u8, folder_id: c_int, out: ?[*]WSResult, max_results: c_int) c_int {
    return main_c.searchV1(query, folder_id, out, max_results);
}

pub export fn ws_list_folder(folder_id: c_int, out: ?[*]WSResult, max_results: c_int) c_int {
    return main_c.listFolderV1(folder_id, out, max_results);
}

pub export fn ws_search_by_example(path: ?[*:0]const u8, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    return main_c.searchByExampleV1(path, folder_id, out, max_results);
}

pub export fn ws_search_by_example_pcm(samples: ?[*]const f32, frames: u64, channels: u32, sample_rate: u32, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    return main_c.searchByExamplePcmV1(samples, frames, channels, sample_rate, folder_id, out, max_results);
}

pub export fn ws_clap_index_pending(folder_id: c_int, max_files: c_int) c_int {
    return main_c.clapIndexPending(folder_id, max_files, null);
}

pub export fn ws_acoustic_index_pending(folder_id: c_int, max_files: c_int) c_int {
    return main_c.acousticIndexPending(folder_id, max_files, null);
}

pub export fn ws_waveform_work_claim(out: ?*WSWaveformWorkItem) c_int {
    const result = out orelse {
        setLastErrorMessage("NullWaveformWorkItem");
        return -1;
    };
    if (result.struct_size < @sizeOf(WSWaveformWorkItem)) {
        setLastErrorMessage("WaveformWorkBufferTooSmall");
        return -1;
    }
    var item = db.waveforms.nextWaveformWork(allocator) catch |err| {
        setLastError(err);
        return -1;
    } orelse return 0;
    defer item.deinit(allocator);
    result.* = std.mem.zeroes(WSWaveformWorkItem);
    result.struct_size = @sizeOf(WSWaveformWorkItem);
    result.version = types.WS_WAVEFORM_WORK_VERSION;
    result.file_id = item.file_id;
    result.content_hash = item.content_hash;
    result.file_size = item.file_size;
    result.mtime_ns = item.mtime_ns;
    const length = @min(item.path.len, result.path.len - 1);
    @memcpy(result.path[0..length], item.path[0..length]);
    return 1;
}

pub export fn ws_waveform_work_fail(file_id: c_int, content_hash: i64, file_size: i64, mtime_ns: i64, permanent: c_int, detail: ?[*:0]const u8) c_int {
    const detail_ptr = detail orelse {
        setLastErrorMessage("NullWaveformFailureDetail");
        return -1;
    };
    db.waveforms.recordWaveformFailure(file_id, content_hash, file_size, mtime_ns, null, permanent != 0, std.mem.span(detail_ptr)) catch |err| {
        setLastError(err);
        return -1;
    };
    return 0;
}

// Not marked superseded: no exact replacement exists. `ws_waveform` returns RMS
// values while the streaming analyzer produces extrema tiers, and the path-keyed
// cache stores opaque host blobs. No maintained host calls them.

const MAX_WAVEFORM_CACHE_BYTES: usize = 64 * 1024 * 1024;

const LegacySourceIdentity = struct { file_size: i64, mtime_ns: i64 };

fn legacySourceIdentity(path: []const u8) !LegacySourceIdentity {
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    return .{
        .file_size = std.math.cast(i64, stat.size) orelse return error.FileTooLarge,
        .mtime_ns = std.math.cast(i64, stat.mtime.nanoseconds) orelse return error.InvalidModificationTime,
    };
}

pub export fn ws_waveform(path: ?[*:0]const u8, out_samples: ?[*]f32, num_points: c_int) c_int {
    const path_ptr = path orelse {
        setLastErrorMessage("NullAudioPath");
        return -1;
    };
    if (num_points < 0) {
        setLastErrorMessage("NegativeSampleCount");
        return -1;
    }
    if (num_points == 0) return 0;
    const samples_ptr = out_samples orelse {
        setLastErrorMessage("NullSamples");
        return -1;
    };
    const path_slice = std.mem.span(path_ptr);
    const n: usize = @intCast(num_points);
    if (db.waveforms.getWaveform(allocator, path_slice) catch null) |cached| {
        defer allocator.free(cached);
        // The cache stores the requested resolution. A different resolution
        // must be regenerated rather than truncated or padded with fake data.
        if (cached.len == n) {
            @memcpy(samples_ptr[0..n], cached);
            return 0;
        }
    }
    const catalog_identity = db.waveforms.legacyWaveformIdentity(path_slice) catch null;
    const source_before = legacySourceIdentity(path_slice) catch null;
    audio.waveform(path_slice, samples_ptr, n) catch |err| {
        setLastError(err);
        return -1;
    };
    if (catalog_identity) |catalog| if (source_before) |before| {
        const after = legacySourceIdentity(path_slice) catch return 0;
        if (catalog.file_size == before.file_size and catalog.mtime_ns == before.mtime_ns and
            before.file_size == after.file_size and before.mtime_ns == after.mtime_ns)
            _ = db.waveforms.saveWaveformIfIdentity(path_slice, catalog, samples_ptr[0..n]) catch false;
    };
    return 0;
}

pub export fn ws_waveform_cache_size(path: ?[*:0]const u8) i64 {
    const path_ptr = path orelse {
        setLastErrorMessage("NullAudioPath");
        return -1;
    };
    const size = db.waveforms.waveformCacheBlobSize(std.mem.span(path_ptr), MAX_WAVEFORM_CACHE_BYTES) catch |err| {
        setLastError(err);
        return -1;
    } orelse return 0;
    return @intCast(size);
}

pub export fn ws_waveform_cache_load(path: ?[*:0]const u8, out_bytes: ?[*]u8, capacity: u64) c_int {
    const path_ptr = path orelse {
        setLastErrorMessage("NullAudioPath");
        return -1;
    };
    if (capacity > MAX_WAVEFORM_CACHE_BYTES or capacity > std.math.maxInt(usize)) {
        setLastErrorMessage("WaveformCacheBufferTooLarge");
        return -1;
    }
    const output = out_bytes orelse {
        setLastErrorMessage("NullWaveformCacheBuffer");
        return -1;
    };
    const loaded = db.waveforms.loadWaveformCacheBlob(std.mem.span(path_ptr), output[0..@intCast(capacity)]) catch |err| {
        setLastError(err);
        return -1;
    } orelse return 0;
    return @intCast(loaded);
}

pub export fn ws_waveform_cache_store(path: ?[*:0]const u8, bytes: ?[*]const u8, size: u64) c_int {
    const path_ptr = path orelse {
        setLastErrorMessage("NullAudioPath");
        return -1;
    };
    if (size == 0 or size > MAX_WAVEFORM_CACHE_BYTES or size > std.math.maxInt(usize)) {
        setLastErrorMessage("InvalidWaveformCacheSize");
        return -1;
    }
    const input = bytes orelse {
        setLastErrorMessage("NullWaveformCacheBytes");
        return -1;
    };
    db.waveforms.saveWaveformCacheBlob(std.mem.span(path_ptr), input[0..@intCast(size)]) catch |err| {
        setLastError(err);
        return -1;
    };
    return 0;
}
