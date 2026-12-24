//! Writes host-rendered PCM as a WAV: bit depth, dither, fades, sizes beyond
//! 4 GiB (RF64) and the source's descriptive chunks.
const std = @import("std");
const ixml = @import("ixml.zig");
const wav_chunks = @import("wav_chunks.zig");

pub const MAX_CHANNELS = 64;
pub const MAX_FADE_SECONDS = 30;
const MAX_CHUNK = 2 * 1024 * 1024;
const BEXT_LEN = 602;

pub const Options = struct {
    sample_rate: u32,
    channels: u16,
    /// 16 and 24 are integers; 32 is IEEE float.
    bits: u16,
    fade_in: f64 = 0,
    fade_out: f64 = 0,
    /// Metadata is copied from this file when it is a RIFF or RF64 WAV.
    source: ?[]const u8 = null,
    source_start: f64 = 0,
};

pub const Writer = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    path: []u8,
    options: Options,
    fade_in: u64,
    fade_out: usize,
    /// Position of the first sample.
    data_start: u64,
    data_len: u64 = 0,
    frames: u64 = 0,
    clipped: u64 = 0,
    finished: bool = false,
    /// Frames held back because the fade-out may still cover them.
    pending: std.ArrayList(f32) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    dither: std.Random.DefaultPrng = .init(0x57415645),

    /// Never replaces an existing file.
    pub fn create(allocator: std.mem.Allocator, io: std.Io, path: []const u8, options: Options) !*Writer {
        if (options.channels == 0 or options.channels > MAX_CHANNELS or options.sample_rate < 1000 or options.sample_rate > 768_000 or
            (options.bits != 16 and options.bits != 24 and options.bits != 32)) return error.InvalidExportOptions;
        for ([_]f64{ options.fade_in, options.fade_out }) |fade| if (!(fade >= 0 and fade <= MAX_FADE_SECONDS)) return error.InvalidExportOptions;
        if (!(options.source_start >= 0 and options.source_start < 1e9)) return error.InvalidExportOptions;
        var header: std.ArrayList(u8) = .empty;
        defer header.deinit(allocator);
        // The placeholder becomes `ds64` when the file outgrows RIFF.
        try header.appendSlice(allocator, "RIFF\x00\x00\x00\x00WAVE");
        try appendChunk(allocator, &header, "JUNK", &.{&@as([28]u8, @splat(0))});
        var mask: u32 = defaultMask(options.channels);
        if (options.source) |source| try copyMetadata(allocator, io, source, options, &header, &mask);
        try appendFormat(allocator, &header, options, mask);
        try header.appendSlice(allocator, "data\x00\x00\x00\x00");

        const self = try allocator.create(Writer);
        errdefer allocator.destroy(self);
        const own_path = try allocator.dupe(u8, path);
        errdefer allocator.free(own_path);
        var file = try std.Io.Dir.createFileAbsolute(io, path, .{ .exclusive = true });
        errdefer {
            file.close(io);
            std.Io.Dir.deleteFileAbsolute(io, path) catch {};
        }
        try file.writePositionalAll(io, header.items, 0);
        const rate: f64 = @floatFromInt(options.sample_rate);
        self.* = .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .path = own_path,
            .options = options,
            .fade_in = @intFromFloat(@round(options.fade_in * rate)),
            .fade_out = @intFromFloat(@round(options.fade_out * rate)),
            .data_start = header.items.len,
        };
        self.options.source = null; // Borrowed from the caller.
        return self;
    }

    /// Removes the file unless `finish` completed it.
    pub fn destroy(self: *Writer) void {
        self.file.close(self.io);
        if (!self.finished) std.Io.Dir.deleteFileAbsolute(self.io, self.path) catch {};
        self.pending.deinit(self.allocator);
        self.bytes.deinit(self.allocator);
        self.allocator.free(self.path);
        self.allocator.destroy(self);
    }

    pub fn write(self: *Writer, samples: []const f32) !void {
        if (self.finished or samples.len % self.options.channels != 0) return error.InvalidExportState;
        if (self.fade_out == 0) return self.encode(samples);
        try self.pending.appendSlice(self.allocator, samples);
        const held = self.fade_out * self.options.channels;
        if (self.pending.items.len <= held) return;
        const ready = self.pending.items.len - held;
        try self.encode(self.pending.items[0..ready]);
        std.mem.copyForwards(f32, self.pending.items[0..held], self.pending.items[ready..]);
        self.pending.shrinkRetainingCapacity(held);
    }

    pub fn finish(self: *Writer) !void {
        if (self.finished) return error.InvalidExportState;
        const channels = self.options.channels;
        const tail = self.pending.items.len / channels;
        if (self.frames + tail == 0) return error.EmptyExport;
        for (0..tail) |frame| {
            const gain = curve(@as(f64, @floatFromInt(tail - frame)) / @as(f64, @floatFromInt(tail)));
            for (self.pending.items[frame * channels ..][0..channels]) |*sample| sample.* *= gain;
        }
        try self.encode(self.pending.items);
        self.pending.clearRetainingCapacity();
        const end = self.data_start + self.data_len;
        if (self.data_len & 1 == 1) try self.file.writePositionalAll(self.io, &.{0}, end);
        const riff_size = end + (self.data_len & 1) - 8;
        var sizes: [28]u8 = @splat(0);
        const wide = riff_size >= std.math.maxInt(u32);
        if (wide) {
            std.mem.writeInt(u64, sizes[0..8], riff_size, .little);
            std.mem.writeInt(u64, sizes[8..16], self.data_len, .little);
            std.mem.writeInt(u64, sizes[16..24], self.frames, .little);
            try self.file.writePositionalAll(self.io, "ds64", 12);
            try self.file.writePositionalAll(self.io, &sizes, 20);
            try self.file.writePositionalAll(self.io, "RF64", 0);
        }
        try self.writeSize(if (wide) std.math.maxInt(u32) else @intCast(riff_size), 4);
        try self.writeSize(if (wide) std.math.maxInt(u32) else @intCast(self.data_len), self.data_start - 4);
        try self.file.sync(self.io);
        self.finished = true;
    }

    fn writeSize(self: *Writer, value: u32, offset: u64) !void {
        var bytes: [4]u8 = undefined;
        std.mem.writeInt(u32, &bytes, value, .little);
        try self.file.writePositionalAll(self.io, &bytes, offset);
    }

    fn encode(self: *Writer, samples: []const f32) !void {
        const channels = self.options.channels;
        self.bytes.clearRetainingCapacity();
        try self.bytes.ensureTotalCapacity(self.allocator, samples.len * (self.options.bits / 8));
        const random = self.dither.random();
        for (samples, 0..) |input, index| {
            const frame = self.frames + index / channels;
            var sample: f64 = if (std.math.isFinite(input)) input else 0;
            if (frame < self.fade_in) sample *= curve(@as(f64, @floatFromInt(frame)) / @as(f64, @floatFromInt(self.fade_in)));
            if (self.options.bits == 32) {
                self.bytes.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(u32, @bitCast(@as(f32, @floatCast(sample))))));
                continue;
            }
            if (@abs(sample) > 1) self.clipped += 1;
            if (self.options.bits == 16) {
                // Triangular dither hides the rounding of quiet tails.
                const noise = if (sample == 0) 0 else random.float(f64) - random.float(f64);
                const value: i16 = @intFromFloat(std.math.clamp(@round(sample * 32768 + noise), -32768, 32767));
                self.bytes.appendSliceAssumeCapacity(&std.mem.toBytes(std.mem.nativeToLittle(i16, value)));
            } else {
                const value: i32 = @intFromFloat(std.math.clamp(@round(sample * 8388608), -8388608, 8388607));
                self.bytes.appendSliceAssumeCapacity(std.mem.toBytes(std.mem.nativeToLittle(i32, value))[0..3]);
            }
        }
        try self.file.writePositionalAll(self.io, self.bytes.items, self.data_start + self.data_len);
        self.data_len += self.bytes.items.len;
        self.frames += samples.len / channels;
    }
};

/// Raised cosine from 0 to 1.
fn curve(progress: f64) f32 {
    return @floatCast(0.5 - 0.5 * @cos(std.math.pi * progress));
}

fn defaultMask(channels: u16) u32 {
    return switch (channels) {
        1 => 0x4,
        2 => 0x3,
        3 => 0x7,
        4 => 0x33,
        6 => 0x3f,
        8 => 0x63f,
        else => 0,
    };
}

fn appendFormat(allocator: std.mem.Allocator, out: *std.ArrayList(u8), options: Options, mask: u32) !void {
    const tag: u16 = if (options.bits == 32) 3 else 1;
    const extensible = options.channels > 2;
    const align_bytes = options.channels * (options.bits / 8);
    var fmt: [48]u8 = @splat(0);
    @memcpy(fmt[0..4], "fmt ");
    std.mem.writeInt(u32, fmt[4..8], if (extensible) 40 else 16, .little);
    std.mem.writeInt(u16, fmt[8..10], if (extensible) 0xfffe else tag, .little);
    std.mem.writeInt(u16, fmt[10..12], options.channels, .little);
    std.mem.writeInt(u32, fmt[12..16], options.sample_rate, .little);
    std.mem.writeInt(u32, fmt[16..20], options.sample_rate * align_bytes, .little);
    std.mem.writeInt(u16, fmt[20..22], align_bytes, .little);
    std.mem.writeInt(u16, fmt[22..24], options.bits, .little);
    std.mem.writeInt(u16, fmt[24..26], 22, .little);
    std.mem.writeInt(u16, fmt[26..28], options.bits, .little);
    std.mem.writeInt(u32, fmt[28..32], mask, .little);
    std.mem.writeInt(u16, fmt[32..34], tag, .little);
    @memcpy(fmt[34..48], "\x00\x00\x00\x00\x10\x00\x80\x00\x00\xaa\x00\x38\x9b\x71");
    try out.appendSlice(allocator, fmt[0..if (extensible) 48 else 24]);
}

const FileSource = struct {
    file: std.Io.File,
    io: std.Io,
    pub fn readExact(self: FileSource, offset: u64, dest: []u8) !void {
        if (try self.file.readPositionalAll(self.io, dest, offset) != dest.len) return error.TruncatedChunk;
    }
};

/// Copies what describes the recording. Markers and loops are left out, as
/// their positions no longer apply. Unreadable metadata is not an error.
fn copyMetadata(allocator: std.mem.Allocator, io: std.Io, path: []const u8, options: Options, out: *std.ArrayList(u8), mask: *u32) !void {
    var file = std.Io.Dir.openFileAbsolute(io, path, .{}) catch return;
    defer file.close(io);
    const size = (file.stat(io) catch return).size;
    const source: FileSource = .{ .file = file, .io = io };
    var prefix: [wav_chunks.PREFIX_LEN]u8 = undefined;
    const prefix_len: usize = @intCast(@min(size, prefix.len));
    source.readExact(0, prefix[0..prefix_len]) catch return;
    var walker = wav_chunks.Walker.init(prefix[0..prefix_len], size) catch return;
    if (walker.endian != .little) return;
    var chunks: [6]?[]u8 = @splat(null);
    defer for (chunks) |chunk| if (chunk) |bytes| allocator.free(bytes);
    const names = [chunks.len]*const [4]u8{ "bext", "iXML", "LIST", "_PMX", "id3 ", "fmt " };
    var count: usize = 0;
    while (walker.next(source) catch null) |chunk| : (count += 1) {
        if (count == 4096) break;
        for (names, &chunks) |name, *slot| {
            if (!chunk.is(name) or slot.* != null or chunk.size > MAX_CHUNK) continue;
            const bytes = try allocator.alloc(u8, @intCast(chunk.size));
            source.readExact(chunk.payload, bytes) catch {
                allocator.free(bytes);
                continue;
            };
            if (std.mem.eql(u8, name, "LIST") and !std.mem.startsWith(u8, bytes, "INFO")) allocator.free(bytes) else slot.* = bytes;
        }
    }
    const format = chunks[5] orelse return;
    if (format.len < 16) return;
    const source_channels = std.mem.readInt(u16, format[2..4], .little);
    const source_rate = std.mem.readInt(u32, format[4..8], .little);
    if (source_rate == 0) return;
    if (format.len >= 40 and std.mem.readInt(u16, format[0..2], .little) == 0xfffe and source_channels == options.channels) {
        mask.* = std.mem.readInt(u32, format[20..24], .little);
    }
    var reference: ?u64 = null;
    if (chunks[0]) |bext| if (bext.len >= BEXT_LEN) {
        const start: f64 = options.source_start * @as(f64, @floatFromInt(source_rate));
        const at = @as(f64, @floatFromInt(std.mem.readInt(u64, bext[338..346], .little))) + start;
        reference = std.math.lossyCast(u64, @round(at * @as(f64, @floatFromInt(options.sample_rate)) / @as(f64, @floatFromInt(source_rate))));
        std.mem.writeInt(u64, bext[338..346], reference.?, .little);
        // This is new audio: no UMID, and loudness has not been measured.
        @memset(bext[348..412], 0);
        if (std.mem.readInt(u16, bext[346..348], .little) >= 2) for (0..5) |index| std.mem.writeInt(u16, bext[412 + index * 2 ..][0..2], 0x7fff, .little);
        const history = std.mem.trimEnd(u8, bext, "\x00")[@min(BEXT_LEN, std.mem.trimEnd(u8, bext, "\x00").len)..];
        var line: [96]u8 = undefined;
        const mode = if (options.channels == 1) "mono" else if (options.channels == 2) "stereo" else "multitrack";
        const own = std.fmt.bufPrint(&line, "A=PCM,F={d},W={d},M={s},T=WaveSearch\r\n", .{ options.sample_rate, options.bits, mode }) catch unreachable;
        const separator: []const u8 = if (history.len > 0 and !std.mem.endsWith(u8, history, "\n")) "\r\n" else "";
        try appendChunk(allocator, out, "bext", &.{ bext[0..BEXT_LEN], history, separator, own });
    };
    if (chunks[1]) |xml| {
        const adjusted = adjustXml(allocator, xml, options, reference, source_channels) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.MalformedXml => try allocator.dupe(u8, xml),
        };
        defer allocator.free(adjusted);
        try appendChunk(allocator, out, "iXML", &.{adjusted});
    }
    for (names[2..5], chunks[2..5]) |name, chunk| if (chunk) |bytes| try appendChunk(allocator, out, name, &.{bytes});
}

/// Corrects the technical values iXML repeats, where the document has them.
fn adjustXml(allocator: std.mem.Allocator, source: []const u8, options: Options, reference: ?u64, source_channels: u16) error{ OutOfMemory, MalformedXml }![]u8 {
    var xml = try allocator.dupe(u8, std.mem.trimEnd(u8, source, "\x00"));
    errdefer allocator.free(xml);
    var numbers: [5][24]u8 = undefined;
    const at = reference orelse 0;
    const values = [_]struct { []const u8, []const u8, bool }{
        .{ "TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_HI", std.fmt.bufPrint(&numbers[0], "{d}", .{at >> 32}) catch unreachable, reference != null },
        .{ "TIMESTAMP_SAMPLES_SINCE_MIDNIGHT_LO", std.fmt.bufPrint(&numbers[1], "{d}", .{at & 0xffffffff}) catch unreachable, reference != null },
        .{ "TIMESTAMP_SAMPLE_RATE", std.fmt.bufPrint(&numbers[2], "{d}", .{options.sample_rate}) catch unreachable, reference != null },
        .{ "FILE_SAMPLE_RATE", std.fmt.bufPrint(&numbers[3], "{d}", .{options.sample_rate}) catch unreachable, true },
        .{ "AUDIO_BIT_DEPTH", std.fmt.bufPrint(&numbers[4], "{d}", .{options.bits}) catch unreachable, true },
    };
    for (values) |value| {
        if (!value[2]) continue;
        const next = try ixml.replace(allocator, xml, &.{ "SPEED", value[0] }, value[1]);
        allocator.free(xml);
        xml = next;
    }
    if (source_channels != options.channels) {
        const next = try ixml.replace(allocator, xml, &.{"TRACK_LIST"}, "");
        allocator.free(xml);
        xml = next;
    }
    return xml;
}

pub fn appendChunk(allocator: std.mem.Allocator, out: *std.ArrayList(u8), id: *const [4]u8, parts: []const []const u8) !void {
    var size: usize = 0;
    for (parts) |part| size += part.len;
    try out.appendSlice(allocator, id);
    try out.appendSlice(allocator, &std.mem.toBytes(std.mem.nativeToLittle(u32, @intCast(size))));
    for (parts) |part| try out.appendSlice(allocator, part);
    if (size & 1 == 1) try out.append(allocator, 0);
}
