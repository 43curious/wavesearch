//! Scripts that place sounds at the playhead of a running editor. Hosts write
//! the text to a file and hand it to the editor's own interpreter.
const std = @import("std");

pub const Editor = enum(u32) { resolve = 1, reaper = 2 };
pub const MAX_CLIPS = 100;
/// `stop` of 0 plays the whole file. Times are in seconds.
pub const Clip = struct { path: []const u8, start: f64 = 0, stop: f64 = 0 };

pub fn write(allocator: std.mem.Allocator, editor: Editor, clips: []const Clip) ![:0]u8 {
    if (clips.len == 0 or clips.len > MAX_CLIPS) return error.InvalidTimelineClip;
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try out.writer.writeAll("local clips = {\n");
    for (clips) |clip| {
        if (clip.path.len == 0 or !std.math.isFinite(clip.start) or !std.math.isFinite(clip.stop) or clip.start < 0 or
            (clip.stop != 0 and clip.stop <= clip.start)) return error.InvalidTimelineClip;
        try out.writer.writeAll("    { path = \"");
        // Decimal escapes leave no character that could end the string.
        for (clip.path) |byte| {
            if (std.ascii.isAlphanumeric(byte)) try out.writer.writeByte(byte) else try out.writer.print("\\{d:0>3}", .{byte});
        }
        try out.writer.print("\", start = {d:.6}, stop = {d:.6} }},\n", .{ clip.start, clip.stop });
    }
    try out.writer.writeAll("}\n");
    try out.writer.writeAll(switch (editor) {
        .resolve => @embedFile("data/timeline-resolve.lua"),
        .reaper => @embedFile("data/timeline-reaper.lua"),
    });
    return allocator.dupeSentinel(u8, out.written(), 0);
}

test "timeline scripts escape paths and reject bad ranges" {
    const allocator = std.testing.allocator;
    const script = try write(allocator, .reaper, &.{ .{ .path = "/a\"] 1.wav", .start = 0.5, .stop = 2 }, .{ .path = "C:\\é" } });
    defer allocator.free(script);
    try std.testing.expect(std.mem.startsWith(u8, script,
        \\local clips = {
        \\    { path = "\047a\034\093\0321\046wav", start = 0.500000, stop = 2.000000 },
        \\    { path = "C\058\092\195\169", start = 0.000000, stop = 0.000000 },
        \\}
        \\
    ));
    try std.testing.expectError(error.InvalidTimelineClip, write(allocator, .resolve, &.{}));
    try std.testing.expectError(error.InvalidTimelineClip, write(allocator, .resolve, &.{.{ .path = "a", .start = 2, .stop = 1 }}));
}
