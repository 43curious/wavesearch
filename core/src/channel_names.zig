//! What a WAV file calls its channels: the track names field recorders write in
//! iXML ("Boom", "Lav 1"), or the speakers of its channel mask.
const std = @import("std");
const ixml = @import("ixml.zig");
const wav_chunks = @import("wav_chunks.zig");

const MAX_CHANNELS = 256;
const MAX_XML = 2 * 1024 * 1024;
const MAX_NAME = 64;
const speakers = [_][]const u8{ "L", "R", "C", "LFE", "Lb", "Rb", "Lc", "Rc", "Cb", "Ls", "Rs", "Tc", "Tfl", "Tfc", "Tfr", "Tbl", "Tbc", "Tbr" };

const Source = struct {
    file: std.Io.File,
    io: std.Io,

    pub fn readExact(self: Source, offset: u64, dest: []u8) !void {
        if (try self.file.readPositionalAll(self.io, dest, offset) != dest.len) return error.TruncatedChunk;
    }
};

/// One name for each channel, empty where the file has none. Files that are
/// not readable as WAV give an empty list.
pub fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const size = (try file.stat(io)).size;
    const source: Source = .{ .file = file, .io = io };
    var prefix: [wav_chunks.PREFIX_LEN]u8 = undefined;
    const prefix_len: usize = @intCast(@min(size, prefix.len));
    try source.readExact(0, prefix[0..prefix_len]);
    var walker = wav_chunks.Walker.init(prefix[0..prefix_len], size) catch return &.{};
    var names: [][]const u8 = &.{};
    var xml: []const u8 = "";
    var count: usize = 0;
    // A damaged tail does not hide what came before it.
    while (walker.next(source) catch null) |chunk| : (count += 1) {
        if (count == 65_536) break;
        if (chunk.is("fmt ") and names.len == 0 and chunk.size >= 16) {
            var format: [40]u8 = @splat(0);
            try source.readExact(chunk.payload, format[0..@intCast(@min(chunk.size, format.len))]);
            const channels = std.mem.readInt(u16, format[2..4], walker.endian);
            if (channels == 0 or channels > MAX_CHANNELS) return &.{};
            names = try arena.alloc([]const u8, channels);
            const extensible = std.mem.readInt(u16, format[0..2], walker.endian) == 0xfffe and chunk.size >= 40;
            nameSpeakers(names, if (extensible) std.mem.readInt(u32, format[20..24], walker.endian) else 0);
        }
        if (chunk.is("iXML") and xml.len == 0 and chunk.size <= MAX_XML) {
            const bytes = try arena.alloc(u8, @intCast(chunk.size));
            try source.readExact(chunk.payload, bytes);
            xml = bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
        }
    }
    nameTracks(arena, names, xml) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.MalformedXml => {},
    };
    return names;
}

fn nameSpeakers(names: [][]const u8, declared: u32) void {
    @memset(names, "");
    // Plain stereo needs no mask; more channels without one are separate tracks.
    const mask = if (declared == 0 and names.len == 2) 0x3 else declared;
    if (names.len < 2 or @popCount(mask) != names.len) return;
    var channel: usize = 0;
    for (speakers, 0..) |speaker, bit| {
        if (mask >> @intCast(bit) & 1 == 0) continue;
        // 5.1 files often place their surround speakers at the back.
        const at_sides = mask & 0x630 == 0x30;
        names[channel] = if (at_sides and bit == 4) "Ls" else if (at_sides and bit == 5) "Rs" else speaker;
        channel += 1;
    }
}

fn nameTracks(arena: std.mem.Allocator, names: [][]const u8, xml: []const u8) error{ OutOfMemory, MalformedXml }!void {
    var tracks = ixml.elements((try ixml.rawText(xml, &.{"TRACK_LIST"})) orelse return);
    while (try tracks.next()) |track| {
        // The interleave index is the channel in this file; the channel index
        // is the recorder's own numbering, which can have gaps.
        const index = try number(track, "INTERLEAVE_INDEX") orelse try number(track, "CHANNEL_INDEX") orelse continue;
        if (index == 0 or index > names.len) continue;
        const raw = (try ixml.rawText(track, &.{"NAME"})) orelse continue;
        const name = std.mem.trim(u8, try ixml.text(arena, raw), " \t\r\n");
        if (name.len == 0 or !std.unicode.utf8ValidateSlice(name)) continue;
        var end = @min(name.len, MAX_NAME);
        while (end < name.len and name[end] & 0xc0 == 0x80) end -= 1;
        names[index - 1] = name[0..end];
    }
}

fn number(track: []const u8, name: []const u8) !?usize {
    const raw = (try ixml.rawText(track, &.{name})) orelse return null;
    return std.fmt.parseInt(usize, std.mem.trim(u8, raw, " \t\r\n"), 10) catch null;
}

test "channels take their names from tracks, then speakers" {
    const support = @import("test_support.zig");
    const io = support.io;
    var arena_state = std.heap.ArenaAllocator.init(support.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const path = try std.fmt.allocPrint(arena, "{s}/poly.wav", .{root});
    const list = "<BWFXML><TRACK_LIST><TRACK_COUNT>3</TRACK_COUNT>" ++
        "<TRACK><CHANNEL_INDEX>1</CHANNEL_INDEX><INTERLEAVE_INDEX>2</INTERLEAVE_INDEX><NAME>Ana &amp; Ben</NAME></TRACK>" ++
        "<TRACK><CHANNEL_INDEX>1</CHANNEL_INDEX><NAME>Boom</NAME><FUNCTION/></TRACK>" ++
        "<TRACK><INTERLEAVE_INDEX>9</INTERLEAVE_INDEX><NAME>Elsewhere</NAME></TRACK>" ++
        "<TRACK><INTERLEAVE_INDEX>3</INTERLEAVE_INDEX><NAME> </NAME></TRACK></TRACK_LIST></BWFXML>";
    const cases = [_]struct { u16, ?u32, []const u8, []const []const u8 }{
        .{ 4, 0x33, list, &.{ "Boom", "Ana & Ben", "Ls", "Rs" } },
        .{ 4, 0, list, &.{ "Boom", "Ana & Ben", "", "" } },
        .{ 6, 0x3f, "", &.{ "L", "R", "C", "LFE", "Ls", "Rs" } },
        .{ 8, 0x63f, "<broken", &.{ "L", "R", "C", "LFE", "Lb", "Rb", "Ls", "Rs" } },
        .{ 2, null, "", &.{ "L", "R" } },
        .{ 1, null, "", &.{""} },
        .{ 3, 0x3, "", &.{ "", "", "" } },
    };
    for (cases) |case| {
        var bytes: std.ArrayList(u8) = .empty;
        try bytes.appendSlice(arena, "RIFF\x00\x00\x00\x00WAVE");
        var format: [40]u8 = @splat(0);
        std.mem.writeInt(u16, format[0..2], if (case[1] == null) 1 else 0xfffe, .little);
        std.mem.writeInt(u16, format[2..4], case[0], .little);
        std.mem.writeInt(u32, format[20..24], case[1] orelse 0, .little);
        const wav_export = @import("wav_export.zig");
        try wav_export.appendChunk(arena, &bytes, "fmt ", &.{format[0..if (case[1] == null) 16 else 40]});
        try wav_export.appendChunk(arena, &bytes, "data", &.{"abcd"});
        if (case[2].len > 0) try wav_export.appendChunk(arena, &bytes, "iXML", &.{case[2]});
        std.mem.writeInt(u32, bytes.items[4..8], @intCast(bytes.items.len - 8), .little);
        try tmp.dir.writeFile(io, .{ .sub_path = "poly.wav", .data = bytes.items });
        const names = try read(arena, io, path);
        try std.testing.expectEqual(case[3].len, names.len);
        for (case[3], names) |expected, name| try std.testing.expectEqualStrings(expected, name);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "poly.wav", .data = "fLaC, which hosts decode themselves" });
    try std.testing.expectEqual(0, (try read(arena, io, path)).len);
}
