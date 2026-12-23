const std = @import("std");
const audio_formats = @import("audio_formats.zig");
const clap_audio = @import("clap_audio.zig");
const audio_file = @import("audio_file.zig");
const sync = @import("sync.zig");

pub fn waveform(path: []const u8, out: [*]f32, num_points: usize) !void {
    if (num_points == 0) return;
    if (audio_formats.isCoreDecodedPath(path)) {
        try waveformFromWav(path, out, num_points);
    } else {
        placeholderWaveform(out, num_points);
    }
}

pub fn appendMetadataText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    return appendMetadataTextIo(allocator, out, sync.blockingIo(), path);
}

pub fn appendMetadataTextIo(allocator: std.mem.Allocator, out: *std.ArrayList(u8), io: std.Io, path: []const u8) !void {
    return appendMetadataTextIoSparse(allocator, out, io, path, @import("wav_metadata.zig").NORMAL_BUDGET);
}

/// Legacy prefix-reader reference for comparisons and byte-parser fuzzing.
/// Production discovery uses the bounded sparse parser in wav_metadata.zig.
pub fn appendMetadataTextFromFileLimit(allocator: std.mem.Allocator, out: *std.ArrayList(u8), reader: audio_file.Reader, max_read: usize) !void {
    const read_size: usize = @intCast(@min(reader.size, max_read));
    if (read_size < 44) return;
    if (read_size <= reader.prefix.len) return appendWavMetadataFromBytes(allocator, out, reader.prefix[0..read_size]);

    const data = try std.heap.c_allocator.alloc(u8, read_size);
    defer std.heap.c_allocator.free(data);
    const bytes_read = try reader.readAll(data, 0);
    try appendWavMetadataFromBytes(allocator, out, data[0..bytes_read]);
}

pub fn appendMetadataTextIoSparse(allocator: std.mem.Allocator, out: *std.ArrayList(u8), io: std.Io, path: []const u8, byte_budget: usize) !void {
    if (!std.ascii.eqlIgnoreCase(std.fs.path.extension(path), ".wav") or byte_budget == 0) return;
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    return appendMetadataTextFromFileSparse(allocator, out, .{ .handle = &file, .io = io, .size = stat.size }, byte_budget);
}

pub fn appendMetadataTextFromFileSparse(allocator: std.mem.Allocator, out: *std.ArrayList(u8), reader: audio_file.Reader, byte_budget: usize) !void {
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    _ = try @import("wav_metadata.zig").read(allocator, out, &description, reader, byte_budget, null);
}

fn appendWavMetadataFromBytes(allocator: std.mem.Allocator, out: *std.ArrayList(u8), data: []const u8) !void {
    if (data.len < 44) return;
    if (!std.mem.eql(u8, data[0..4], "RIFF") or !std.mem.eql(u8, data[8..12], "WAVE")) return;

    var pos: usize = 12;
    while (pos + 8 <= data.len) {
        const chunk_id = data[pos .. pos + 4];
        const chunk_size: usize = @intCast(std.mem.readInt(u32, data[pos + 4 .. pos + 8][0..4], .little));
        pos += 8;
        if (pos > data.len) break;
        const end = @min(pos + chunk_size, data.len);
        const chunk = data[pos..end];

        if (std.mem.eql(u8, chunk_id, "bext")) {
            // BWF description/originator/originator ref fields are fixed-width
            // ASCII-ish text near the start of the chunk.
            try appendCleanText(allocator, out, chunk[0..@min(chunk.len, 602)]);
        } else if (std.mem.eql(u8, chunk_id, "iXML") or std.mem.eql(u8, chunk_id, "_PMX")) {
            try appendCleanText(allocator, out, chunk);
        } else if (std.mem.eql(u8, chunk_id, "LIST")) {
            try appendListInfoText(allocator, out, chunk);
        }

        pos += chunk_size + (chunk_size & 1);
    }
}

fn appendListInfoText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), chunk: []const u8) !void {
    if (chunk.len < 4) return;
    if (!std.mem.eql(u8, chunk[0..4], "INFO")) return;
    var pos: usize = 4;
    while (pos + 8 <= chunk.len) {
        const size: usize = @intCast(std.mem.readInt(u32, chunk[pos + 4 .. pos + 8][0..4], .little));
        pos += 8;
        const end = @min(pos + size, chunk.len);
        try appendCleanText(allocator, out, chunk[pos..end]);
        pos += size + (size & 1);
    }
}

fn appendCleanText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    var last_space = true;
    for (bytes) |b| {
        if (b == 0) continue;
        const ch = std.ascii.toLower(b);
        const keep = std.ascii.isAlphanumeric(ch);
        if (keep) {
            if (out.items.len > 0 and last_space) try out.append(allocator, ' ');
            try out.append(allocator, ch);
            last_space = false;
        } else if (!last_space) {
            last_space = true;
        }
    }
}

pub fn durationMs(path: []const u8) !i32 {
    return durationMsIo(sync.blockingIo(), path);
}

pub fn durationMsIo(io: std.Io, path: []const u8) !i32 {
    if (!audio_formats.isCoreDecodedPath(path)) return 0;
    return clap_audio.durationMsFile(io, path);
}

pub fn durationMsFromFile(reader: audio_file.Reader, path: []const u8) !i32 {
    if (!audio_formats.isCoreDecodedPath(path)) return 0;
    return clap_audio.durationMsFromFile(reader);
}

fn waveformFromWav(path: []const u8, out: [*]f32, num_points: usize) !void {
    const samples = try clap_audio.decodeFingerprintFile(std.heap.c_allocator, sync.blockingIo(), path);
    defer std.heap.c_allocator.free(samples);
    for (0..num_points) |point| {
        const first = point * samples.len / num_points;
        const end = (point + 1) * samples.len / num_points;
        if (end <= first) {
            out[point] = @abs(samples[@min(first, samples.len - 1)]);
            continue;
        }
        var energy: f64 = 0;
        for (samples[first..end]) |sample| energy += @as(f64, sample) * sample;
        out[point] = @floatCast(@sqrt(energy / @as(f64, @floatFromInt(end - first))));
    }
}

fn placeholderWaveform(out: [*]f32, num_points: usize) void {
    for (0..num_points) |i| {
        const t = @as(f32, @floatFromInt(i)) / @as(f32, @floatFromInt(num_points));
        const v = @abs(std.math.sin(t * 12.0) * 0.6 +
            std.math.sin(t * 7.3) * 0.3 +
            std.math.sin(t * 23.0) * 0.1);
        out[i] = v;
    }
}
