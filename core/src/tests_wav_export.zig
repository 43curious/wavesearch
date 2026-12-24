const std = @import("std");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const clap_audio = @import("clap_audio.zig");
const wav_export = @import("wav_export.zig");
const wav_metadata = @import("wav_metadata.zig");

fn read(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(io, name, allocator, .limited(16 * 1024 * 1024));
}

fn chunk(bytes: []const u8, id: []const u8) []const u8 {
    const at = std.mem.indexOf(u8, bytes, id).?;
    return bytes[at + 8 ..][0..std.mem.readInt(u32, bytes[at + 4 ..][0..4], .little)];
}

test "exports write each bit depth with fades and never replace a file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const ones: [2 * 1000]f32 = @splat(0.5);
    for ([_]u16{ 16, 24, 32 }) |bits| {
        const path = try std.fmt.allocPrint(allocator, "{s}/é {d}.wav", .{ root, bits });
        defer allocator.free(path);
        const options: wav_export.Options = .{ .sample_rate = 1000, .channels = 2, .bits = bits, .fade_in = 0.1, .fade_out = 0.2 };
        {
            const writer = try wav_export.Writer.create(allocator, io, path, options);
            defer writer.destroy();
            for (0..10) |index| try writer.write(ones[index * 200 ..][0..200]);
            try writer.finish();
            try std.testing.expectEqual(1000, writer.frames);
        }
        try std.testing.expectError(error.PathAlreadyExists, wav_export.Writer.create(allocator, io, path, options));
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
        defer file.close(io);
        const info = try clap_audio.headerInfo(.{ .handle = &file, .io = io, .size = (try file.stat(io)).size });
        try std.testing.expectEqual(clap_audio.HeaderInfo{ .duration_ms = 1000, .channels = 2, .sample_rate = 1000, .bit_depth = bits, .encoding = if (bits == 32) 3 else 1 }, info);
        if (bits != 32) continue;
        const bytes = try read(tmp.dir, std.fs.path.basename(path));
        defer allocator.free(bytes);
        const data = chunk(bytes, "data");
        const at = struct {
            fn at(samples: []const u8, frame: usize) f32 {
                return @bitCast(std.mem.readInt(u32, samples[frame * 8 ..][0..4], .little));
            }
        }.at;
        try std.testing.expectEqual(0, at(data, 0));
        try std.testing.expectApproxEqAbs(0.25, at(data, 50), 1e-6);
        try std.testing.expectEqual(0.5, at(data, 500));
        try std.testing.expectApproxEqAbs(0.25, at(data, 900), 1e-6);
        try std.testing.expect(at(data, 999) < 0.001);
    }
    // Loud audio is counted, and an abandoned export leaves nothing behind.
    const loud = try std.fmt.allocPrint(allocator, "{s}/loud.wav", .{root});
    defer allocator.free(loud);
    const writer = try wav_export.Writer.create(allocator, io, loud, .{ .sample_rate = 48_000, .channels = 1, .bits = 24 });
    try writer.write(&.{ 1.5, -2, 1, 0 });
    try std.testing.expectEqual(2, writer.clipped);
    writer.destroy();
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "loud.wav", .{}));
}

test "exports keep the source's descriptive metadata and correct its timing" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(allocator);
    try source.appendSlice(allocator, "RIFF\x00\x00\x00\x00WAVE");
    var bext: [602 + 9]u8 = @splat(0);
    @memcpy(bext[0..9], "Old hinge");
    std.mem.writeInt(u64, bext[338..346], 48_000 * 10, .little);
    std.mem.writeInt(u16, bext[346..348], 2, .little);
    bext[348] = 7;
    @memcpy(bext[602..], "A=PCM,W=8");
    try wav_export.appendChunk(allocator, &source, "bext", &.{&bext});
    try wav_export.appendChunk(allocator, &source, "iXML", &.{"<BWFXML><SCENE>12</SCENE><SPEED><FILE_SAMPLE_RATE>48000</FILE_SAMPLE_RATE><TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO>480000</TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO></SPEED><TRACK_LIST><TRACK/></TRACK_LIST></BWFXML>\x00"});
    try wav_export.appendChunk(allocator, &source, "LIST", &.{"INFOINAM\x04\x00\x00\x00Gate"});
    try wav_export.appendChunk(allocator, &source, "cue ", &.{"\x00\x00\x00\x00"});
    try wav_export.appendChunk(allocator, &source, "fmt ", &.{"\x01\x00\x02\x00\x80\xbb\x00\x00\x00\xee\x02\x00\x04\x00\x10\x00"});
    try wav_export.appendChunk(allocator, &source, "data", &.{"\x00\x00\x00\x00"});
    std.mem.writeInt(u32, source.items[4..8], @intCast(source.items.len - 8), .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "source.wav", .data = source.items });
    const from = try std.fs.path.join(allocator, &.{ root, "source.wav" });
    defer allocator.free(from);
    const to = try std.fs.path.join(allocator, &.{ root, "out.wav" });
    defer allocator.free(to);
    const writer = try wav_export.Writer.create(allocator, io, to, .{ .sample_rate = 96_000, .channels = 1, .bits = 24, .source = from, .source_start = 2.5 });
    try writer.write(&.{0.5});
    try writer.finish();
    writer.destroy();
    const bytes = try read(tmp.dir, "out.wav");
    defer allocator.free(bytes);
    const written = chunk(bytes, "bext");
    try std.testing.expect(std.mem.startsWith(u8, written, "Old hinge\x00"));
    try std.testing.expectEqual(96_000 * 12.5, @as(f64, @floatFromInt(std.mem.readInt(u64, written[338..346], .little))));
    try std.testing.expectEqual(0, written[348]);
    try std.testing.expectEqualStrings("A=PCM,W=8\r\nA=PCM,F=96000,W=24,M=mono,T=WaveSearch\r\n", written[602..]);
    try std.testing.expectEqualStrings("<BWFXML><SCENE>12</SCENE><SPEED><FILE_SAMPLE_RATE>96000</FILE_SAMPLE_RATE><TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO>1200000</TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO></SPEED><TRACK_LIST></TRACK_LIST></BWFXML>", chunk(bytes, "iXML"));
    try std.testing.expect(std.mem.indexOf(u8, bytes, "cue ") == null);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    var file = try std.Io.Dir.openFileAbsolute(io, to, .{});
    defer file.close(io);
    try std.testing.expect(!try wav_metadata.read(allocator, &all, &description, .{ .handle = &file, .io = io, .size = bytes.len }, 1 << 20, null));
    try std.testing.expectEqualStrings("old hinge gate", description.items);
}
