const std = @import("std");
const query_cancel = @import("query.zig");
const audio_file = @import("audio_file.zig");
const wave64 = @import("wave64.zig");
const wav_chunks = @import("wav_chunks.zig");

/// Audio contract for the selected CLAP ONNX model pack.
pub const SAMPLE_RATE: u32 = 48_000;
pub const FINGERPRINT_SAMPLE_RATE: u32 = 16_000;
pub const MAX_FINGERPRINT_SECONDS: usize = 300;
pub const MAX_EXTERNAL_PCM_SECONDS: usize = 60;
pub const WINDOW_SAMPLES: usize = 480_000;
pub const WINDOW_SECONDS: usize = 10;
/// Revision includes center cropping, whole-waveform repeats plus zero tail,
/// a 32-tap/1025-phase Blackman-windowed sinc resampler, and the CLAP int16
/// compatibility round-trip.
pub const PREPROCESSING_REVISION = "clap-waveform-48k-mono-10s-sinc32-repeat-zero-i16rt-multi5-mean-l2-v2";
pub const MAX_AUDIO_WINDOWS: usize = 5;

pub const MAX_WAV_BYTES: u64 = 1024 * 1024 * 1024;
pub const MAX_CHUNK_BYTES: u64 = 1024 * 1024 * 1024;
pub const MAX_SAMPLE_RATE: u32 = 384_000;
pub const MAX_CHANNELS: u16 = 256;

const FILTER_RADIUS: usize = 16;
const FILTER_TAPS: usize = FILTER_RADIUS * 2;
const FILTER_PHASES: usize = 1024;
const SCRATCH_BYTES: usize = 64 * 1024;

const Encoding = enum { pcm, float };

const Format = struct {
    encoding: Encoding,
    channels: u16,
    sample_rate: u32,
    block_align: u16,
    container_bits: u16,
    valid_bits: u16,
    unsigned_pcm8: bool = true,
};

const Parsed = struct {
    endian: std.builtin.Endian,
    format: Format,
    data_offset: u64,
    data_size: u64,
    frames: usize,
};

const Input = union(enum) {
    bytes: []const u8,
    file: audio_file.Reader,

    fn len(self: Input) u64 {
        return switch (self) {
            .bytes => |bytes| bytes.len,
            .file => |file| file.size,
        };
    }

    pub fn readExact(self: Input, offset: u64, dest: []u8) !void {
        try query_cancel.check();
        const end = std.math.add(u64, offset, dest.len) catch return error.TruncatedWav;
        if (end > self.len()) return error.TruncatedWav;
        switch (self) {
            .bytes => |bytes| {
                const start: usize = @intCast(offset);
                @memcpy(dest, bytes[start .. start + dest.len]);
            },
            .file => |file| {
                const got = try file.readAll(dest, offset);
                if (got != dest.len) return error.TruncatedWav;
            },
        }
        try query_cancel.check();
    }
};

pub fn canonicalizeInterleavedPcm(allocator: std.mem.Allocator, samples: []const f32, frames: usize, channels: u16, sample_rate: u32) ![]f32 {
    try query_cancel.check();
    if (frames == 0 or channels == 0 or channels > MAX_CHANNELS or sample_rate == 0 or sample_rate > MAX_SAMPLE_RATE) return error.InvalidPcmContract;
    if (frames > @as(usize, sample_rate) * MAX_EXTERNAL_PCM_SECONDS) return error.ExternalPcmDurationLimit;
    const expected = std.math.mul(usize, frames, channels) catch return error.AudioTooLarge;
    if (samples.len != expected) return error.InvalidPcmContract;
    const mono = try allocator.alloc(f32, frames);
    defer allocator.free(mono);
    for (mono, 0..) |*destination, frame| {
        if (frame % 1024 == 0) try query_cancel.check();
        var sum: f64 = 0;
        for (0..channels) |channel| {
            const value = samples[frame * channels + channel];
            if (!std.math.isFinite(value)) return error.NonFiniteSample;
            sum += value;
        }
        destination.* = @floatCast(sum / @as(f64, @floatFromInt(channels)));
    }
    const output_count = (@as(u128, frames) * FINGERPRINT_SAMPLE_RATE) / sample_rate;
    if (output_count == 0 or output_count > std.math.maxInt(usize)) return error.AudioTooLarge;
    const output = try allocator.alloc(f32, @intCast(output_count));
    errdefer allocator.free(output);
    if (sample_rate == FINGERPRINT_SAMPLE_RATE) {
        for (output, mono, 0..) |*destination, value, index| {
            if (index % 1024 == 0) try query_cancel.check();
            destination.* = int16CompatibilityRoundTrip(value);
        }
        try query_cancel.check();
        return output;
    }
    const table = try makePolyphaseTable(allocator, sample_rate, FINGERPRINT_SAMPLE_RATE);
    defer table.deinit(allocator);
    var step = RationalStep.init(0, sample_rate, FINGERPRINT_SAMPLE_RATE);
    for (output, 0..) |*destination, index| {
        if (index % 1024 == 0) try query_cancel.check();
        destination.* = int16CompatibilityRoundTrip(resampleAt(mono, 0, mono.len, step, false, table.weights()));
        step.advance();
    }
    try query_cancel.check();
    return output;
}

pub fn durationMsFile(io: std.Io, path: []const u8) !i32 {
    var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    return durationMsFromFile(.{ .handle = &file, .io = io, .size = stat.size });
}

pub const HeaderInfo = struct { duration_ms: i32, channels: u32, sample_rate: u32, bit_depth: u32, encoding: u32 };

/// Reuse the canonical validated WAV/RF64/Wave64/AIFF headers without reading sample data.
pub fn headerInfo(reader: audio_file.Reader) !HeaderInfo {
    var remaining: usize = 65_552;
    var bounded = reader;
    bounded.read_limit = &remaining;
    return headerInfoFromParsed(try parseAudioWithOptions(.{ .file = bounded }, true));
}

fn headerInfoFromParsed(parsed: Parsed) HeaderInfo {
    const milliseconds = (@as(u128, parsed.frames) * 1000) / parsed.format.sample_rate;
    return .{ .duration_ms = @intCast(@min(milliseconds, std.math.maxInt(i32))), .channels = parsed.format.channels, .sample_rate = parsed.format.sample_rate, .bit_depth = parsed.format.valid_bits, .encoding = if (parsed.format.encoding == .pcm) 1 else 3 };
}

pub fn durationMsFromFile(reader: audio_file.Reader) !i32 {
    const parsed = try parseAudio(.{ .file = reader });
    const milliseconds = (@as(u128, parsed.frames) * 1000) / parsed.format.sample_rate;
    return @intCast(@min(milliseconds, std.math.maxInt(i32)));
}

pub fn preprocessFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]f32 {
    try query_cancel.check();
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > MAX_WAV_BYTES) return error.FileTooLarge;
    const input: Input = .{ .file = .{ .handle = &file, .io = io, .size = stat.size } };
    return preprocessInput(allocator, input);
}

pub fn preprocessWavBytes(allocator: std.mem.Allocator, bytes: []const u8) ![]f32 {
    try query_cancel.check();
    if (bytes.len > MAX_WAV_BYTES) return error.FileTooLarge;
    return preprocessInput(allocator, .{ .bytes = bytes });
}

pub const WindowReader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    size: u64,
    parsed: Parsed,
    destination_frames: usize,
    window_count: usize,
    next_window: usize = 0,
    coefficients: ?Polyphase,
    /// Decode buffers reused by every window; they grow to the largest
    /// window's source range instead of being allocated per window.
    mono: []f32 = &.{},
    scratch: []u8 = &.{},

    pub fn initFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !WindowReader {
        try query_cancel.check();
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > MAX_WAV_BYTES) return error.FileTooLarge;
        const input: Input = .{ .file = .{ .handle = &file, .io = io, .size = stat.size } };
        const parsed = try parseAudio(input);
        const destination_frames = try resampledFrameCount(parsed.frames, parsed.format.sample_rate, SAMPLE_RATE);
        const planned_windows = audioWindowCount(destination_frames);
        const coefficients = if (parsed.format.sample_rate == SAMPLE_RATE) null else try makePolyphaseTable(allocator, parsed.format.sample_rate, SAMPLE_RATE);
        errdefer if (coefficients) |table| table.deinit(allocator);
        // Cheap rejections come first. See validateFiniteFloatData for why the
        // whole timeline is checked although windows read only part of it.
        if (parsed.format.encoding == .float) try validateFiniteFloatData(allocator, input, parsed);
        return .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .size = stat.size,
            .parsed = parsed,
            .destination_frames = destination_frames,
            .window_count = planned_windows,
            .coefficients = coefficients,
        };
    }

    pub fn deinit(self: *WindowReader) void {
        self.allocator.free(self.mono);
        self.allocator.free(self.scratch);
        if (self.coefficients) |table| table.deinit(self.allocator);
        self.file.close(self.io);
        self.* = undefined;
    }

    pub fn count(self: *const WindowReader) usize {
        return self.window_count;
    }

    pub fn next(self: *WindowReader, output: []f32) !bool {
        try query_cancel.check();
        if (output.len != WINDOW_SAMPLES) return error.InvalidWindowSize;
        if (self.next_window >= self.window_count) return false;
        const start = audioWindowStart(self.destination_frames, self.window_count, self.next_window);
        try self.readAt(start, output);
        self.next_window += 1;
        return true;
    }

    /// Render an explicitly planned window without advancing the baseline reader.
    /// Short sources retain the canonical repeat/zero-pad contract.
    pub fn readAt(self: *WindowReader, start: usize, output: []f32) !void {
        try query_cancel.check();
        if (output.len != WINDOW_SAMPLES) return error.InvalidWindowSize;
        if (start > self.destination_frames -| WINDOW_SAMPLES) return error.InvalidFrameRange;
        const input: Input = .{ .file = .{ .handle = &self.file, .io = self.io, .size = self.size } };
        const range = windowSourceRange(self.parsed.frames, self.parsed.format.sample_rate, self.destination_frames, start);
        if (self.scratch.len == 0) self.scratch = try self.allocator.alloc(u8, SCRATCH_BYTES);
        if (self.mono.len < range.count) {
            self.allocator.free(self.mono);
            self.mono = &.{};
            self.mono = try self.allocator.alloc(f32, range.count);
        }
        const mono = self.mono[0..range.count];
        try decodeMonoInto(input, self.parsed, range.start, mono, self.scratch);
        try renderWindowFromMono(mono, range.start, self.parsed.frames, self.parsed.format.sample_rate, self.destination_frames, start, output, weightsOf(self.coefficients));
    }

    /// Whole-source mono energy for the opt-in coverage experiment. Callers
    /// supply a bounded bin array; decode buffers never grow with duration.
    pub fn energyBins(self: *WindowReader, bins: []f64) !void {
        if (bins.len == 0 or bins.len > 4096) return error.InvalidEnergyBins;
        @memset(bins, 0);
        const mono = try self.allocator.alloc(f32, 8192);
        defer self.allocator.free(mono);
        const scratch = try self.allocator.alloc(u8, SCRATCH_BYTES);
        defer self.allocator.free(scratch);
        const input: Input = .{ .file = .{ .handle = &self.file, .io = self.io, .size = self.size } };
        var offset: usize = 0;
        while (offset < self.parsed.frames) {
            const amount = @min(mono.len, self.parsed.frames - offset);
            try decodeMonoInto(input, self.parsed, offset, mono[0..amount], scratch);
            for (mono[0..amount], 0..) |value, index| {
                const bin: usize = @intCast((@as(u128, offset + index) * bins.len) / self.parsed.frames);
                bins[bin] += @as(f64, value) * value;
            }
            offset += amount;
        }
        for (bins, 0..) |*value, index| {
            // ceil boundaries match floor(frame * bin_count / frame_count).
            const first = (@as(u128, index) * self.parsed.frames + bins.len - 1) / bins.len;
            const end = (@as(u128, index + 1) * self.parsed.frames + bins.len - 1) / bins.len;
            if (end > first) value.* /= @as(f64, @floatFromInt(end - first));
        }
    }
};

fn audioWindowCount(destination_frames: usize) usize {
    if (destination_frames <= WINDOW_SAMPLES) return 1;
    const natural = 1 + (destination_frames - WINDOW_SAMPLES + WINDOW_SAMPLES - 1) / WINDOW_SAMPLES;
    return @min(MAX_AUDIO_WINDOWS, natural);
}

fn audioWindowStart(destination_frames: usize, count: usize, index: usize) usize {
    if (destination_frames <= WINDOW_SAMPLES or count <= 1) return 0;
    return @intCast((@as(u128, index) * (destination_frames - WINDOW_SAMPLES)) / (count - 1));
}

const SourceRange = struct { start: usize, count: usize };

/// Source frames that one rendered window reads, including resampler taps.
fn windowSourceRange(frames: usize, sample_rate: u32, destination_frames: usize, destination_start: usize) SourceRange {
    const is_short = destination_frames < WINDOW_SAMPLES;
    if (!is_short and sample_rate != SAMPLE_RATE) {
        const first_base = sourceBase(destination_start, sample_rate, SAMPLE_RATE);
        const last_base = sourceBase(destination_start + WINDOW_SAMPLES - 1, sample_rate, SAMPLE_RATE);
        const start = first_base -| FILTER_RADIUS;
        return .{ .start = start, .count = @min(frames, last_base + FILTER_RADIUS + 2) - start };
    }
    if (!is_short) return .{ .start = destination_start, .count = WINDOW_SAMPLES };
    return .{ .start = 0, .count = frames };
}

/// Renders one canonical window from the mono source frames that
/// `windowSourceRange` selects. File and host PCM inputs share this step.
fn renderWindowFromMono(mono: []const f32, source_start: usize, frames: usize, sample_rate: u32, destination_frames: usize, destination_start: usize, output: []f32, coefficients: ?[]const f32) !void {
    const is_short = destination_frames < WINDOW_SAMPLES;
    if (sample_rate == SAMPLE_RATE) {
        const repeated = if (is_short) (WINDOW_SAMPLES / mono.len) * mono.len else WINDOW_SAMPLES;
        for (output, 0..) |*sample, i| {
            if (i % 1024 == 0) try query_cancel.check();
            sample.* = int16CompatibilityRoundTrip(if (is_short and i >= repeated) 0 else mono[if (is_short) i % mono.len else i]);
        }
        try query_cancel.check();
        return;
    }
    const table = coefficients orelse return error.ResamplerFailure;
    const repeated = if (is_short) (WINDOW_SAMPLES / destination_frames) * destination_frames else WINDOW_SAMPLES;
    var step = RationalStep.init(destination_start, sample_rate, SAMPLE_RATE);
    for (output, 0..) |*sample, i| {
        if (i % 1024 == 0) try query_cancel.check();
        if (is_short and i >= repeated) {
            sample.* = 0;
            continue;
        }
        // Short sources wrap their destination index, so only long ones step.
        const value = if (is_short) resampleOne(mono, source_start, frames, i % destination_frames, sample_rate, SAMPLE_RATE, true, table) else resampleAt(mono, source_start, frames, step, false, table);
        if (!is_short) step.advance();
        if (!std.math.isFinite(value)) return error.NonFiniteSample;
        sample.* = int16CompatibilityRoundTrip(value);
    }
    try query_cancel.check();
}

/// Full-timeline decoder with bounded source/work buffers and fused Float
/// validation. Sparse semantic windows deliberately keep their separate pass.
pub const FingerprintReader = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    path: []u8,
    stat: std.Io.File.Stat,
    parsed: Parsed,
    output_count: usize,
    output_start: usize = 0,
    validated_until: usize = 0,
    mono: []f32,
    scratch: []u8,
    coefficients: ?Polyphase,
    pub const max_chunk = 8192;

    pub fn initFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !FingerprintReader {
        try query_cancel.check();
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > MAX_WAV_BYTES) return error.FileTooLarge;
        const parsed = try parseAudio(.{ .file = .{ .handle = &file, .io = io, .size = stat.size } });
        if (parsed.frames > @as(u64, parsed.format.sample_rate) * MAX_FINGERPRINT_SECONDS) return error.FingerprintDurationLimit;
        const output_count = (@as(u64, parsed.frames) * FINGERPRINT_SAMPLE_RATE) / parsed.format.sample_rate;
        if (output_count == 0 or output_count > std.math.maxInt(usize)) return error.EmptyAudio;
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        const mono = try allocator.alloc(f32, ((max_chunk + 1) * @as(usize, parsed.format.sample_rate)) / FINGERPRINT_SAMPLE_RATE + FILTER_TAPS + 4);
        errdefer allocator.free(mono);
        const scratch = try allocator.alloc(u8, SCRATCH_BYTES);
        errdefer allocator.free(scratch);
        const coefficients = if (parsed.format.sample_rate == FINGERPRINT_SAMPLE_RATE) null else try makePolyphaseTable(allocator, parsed.format.sample_rate, FINGERPRINT_SAMPLE_RATE);
        return .{ .allocator = allocator, .io = io, .file = file, .path = owned_path, .stat = stat, .parsed = parsed, .output_count = @intCast(output_count), .mono = mono, .scratch = scratch, .coefficients = coefficients };
    }

    pub fn deinit(self: *FingerprintReader) void {
        if (self.coefficients) |table| table.deinit(self.allocator);
        self.allocator.free(self.scratch);
        self.allocator.free(self.mono);
        self.allocator.free(self.path);
        self.file.close(self.io);
        self.* = undefined;
    }

    pub fn next(self: *FingerprintReader, output: []f32) !usize {
        try query_cancel.check();
        if (output.len == 0 or output.len > max_chunk) return error.InvalidWindowSize;
        if (self.output_start == self.output_count) {
            if (self.validated_until != self.parsed.frames) return error.TruncatedAudio;
            const current = try std.Io.Dir.cwd().statFile(self.io, self.path, .{});
            const after = try self.file.stat(self.io);
            if (current.inode != self.stat.inode or current.size != self.stat.size or current.mtime.nanoseconds != self.stat.mtime.nanoseconds or current.ctime.nanoseconds != self.stat.ctime.nanoseconds or after.size != self.stat.size or after.mtime.nanoseconds != self.stat.mtime.nanoseconds or after.ctime.nanoseconds != self.stat.ctime.nanoseconds) return error.FileChangedDuringScan;
            return 0;
        }
        const end = @min(self.output_count, self.output_start + output.len);
        const rate = self.parsed.format.sample_rate;
        const first_base = sourceBase(self.output_start, rate, FINGERPRINT_SAMPLE_RATE);
        const last_base = sourceBase(end - 1, rate, FINGERPRINT_SAMPLE_RATE);
        const first = if (self.coefficients == null) self.output_start else first_base -| FILTER_RADIUS;
        const last = if (end == self.output_count) self.parsed.frames else if (self.coefficients == null) end else @min(self.parsed.frames, last_base + FILTER_RADIUS + 2);
        // Every source frame must be decoded, including the final fractional
        // resampling tail. Supported rate ratios keep adjacent ranges overlapping.
        if (first > self.validated_until or last - first > self.mono.len) return error.InvalidFrameRange;
        const mono = self.mono[0 .. last - first];
        try decodeMonoInto(.{ .file = .{ .handle = &self.file, .io = self.io, .size = self.stat.size } }, self.parsed, first, mono, self.scratch);
        self.validated_until = last;
        var step = RationalStep.init(self.output_start, rate, FINGERPRINT_SAMPLE_RATE);
        for (output[0 .. end - self.output_start], self.output_start..) |*destination, index| {
            if (index % 1024 == 0) try query_cancel.check();
            defer step.advance();
            const value = if (self.coefficients) |table| resampleAt(mono, first, self.parsed.frames, step, false, table.weights()) else mono[index - first];
            if (!std.math.isFinite(value)) return error.NonFiniteSample;
            destination.* = int16CompatibilityRoundTrip(value);
        }
        const count = end - self.output_start;
        self.output_start = end;
        return count;
    }
};

/// Host-decoded PCM for formats the core cannot parse. Frames arrive in order
/// and are downmixed like `decodeMonoInto`. Fingerprint samples and CLAP
/// windows equal the file readers' output for the same mono source; buffers
/// are bounded by one fingerprint chunk and the planned window ranges.
pub const PcmStream = struct {
    allocator: std.mem.Allocator,
    frames: usize,
    channels: u16,
    sample_rate: u32,
    received: usize = 0,
    fingerprint: ?FingerprintState = null,
    windows: ?WindowState = null,

    const FingerprintState = struct {
        output_count: usize,
        output_start: usize = 0,
        mono: std.ArrayList(f32) = .empty,
        mono_start: usize = 0,
        coefficients: ?Polyphase,
    };

    const WindowState = struct {
        destination_frames: usize,
        count: usize,
        starts: [MAX_AUDIO_WINDOWS]usize = @splat(0),
        ranges: [MAX_AUDIO_WINDOWS]SourceRange = @splat(.{ .start = 0, .count = 0 }),
        sources: [MAX_AUDIO_WINDOWS]std.ArrayList(f32) = @splat(.empty),
        rendered: [MAX_AUDIO_WINDOWS]?[]f32 = @splat(null),
        coefficients: ?Polyphase,
    };

    /// Why `frames` at `sample_rate` cannot produce a v3 fingerprint, if so.
    pub fn fingerprintLimit(frames: usize, sample_rate: u32) ?anyerror {
        if (frames > @as(u64, sample_rate) * MAX_FINGERPRINT_SECONDS) return error.FingerprintDurationLimit;
        if ((@as(u64, frames) * FINGERPRINT_SAMPLE_RATE) / sample_rate == 0) return error.EmptyAudio;
        return null;
    }

    pub fn init(allocator: std.mem.Allocator, frames: usize, channels: u16, sample_rate: u32, want_fingerprint: bool, want_windows: bool) !PcmStream {
        if (frames == 0 or channels == 0 or channels > MAX_CHANNELS or sample_rate == 0 or sample_rate > MAX_SAMPLE_RATE) return error.InvalidPcmContract;
        var stream: PcmStream = .{ .allocator = allocator, .frames = frames, .channels = channels, .sample_rate = sample_rate };
        errdefer stream.deinit();
        if (want_fingerprint) {
            if (fingerprintLimit(frames, sample_rate)) |err| return err;
            stream.fingerprint = .{
                .output_count = @intCast((@as(u64, frames) * FINGERPRINT_SAMPLE_RATE) / sample_rate),
                .coefficients = if (sample_rate == FINGERPRINT_SAMPLE_RATE) null else try makePolyphaseTable(allocator, sample_rate, FINGERPRINT_SAMPLE_RATE),
            };
        }
        if (want_windows) {
            const destination_frames = try resampledFrameCount(frames, sample_rate, SAMPLE_RATE);
            var state: WindowState = .{
                .destination_frames = destination_frames,
                .count = audioWindowCount(destination_frames),
                .coefficients = if (sample_rate == SAMPLE_RATE) null else try makePolyphaseTable(allocator, sample_rate, SAMPLE_RATE),
            };
            for (0..state.count) |index| {
                state.starts[index] = audioWindowStart(destination_frames, state.count, index);
                state.ranges[index] = windowSourceRange(frames, sample_rate, destination_frames, state.starts[index]);
            }
            stream.windows = state;
        }
        return stream;
    }

    pub fn deinit(self: *PcmStream) void {
        if (self.fingerprint) |*state| {
            state.mono.deinit(self.allocator);
            if (state.coefficients) |table| table.deinit(self.allocator);
        }
        if (self.windows) |*state| {
            for (&state.sources) |*source| source.deinit(self.allocator);
            for (state.rendered) |window| if (window) |samples| self.allocator.free(samples);
            if (state.coefficients) |table| table.deinit(self.allocator);
        }
        self.* = undefined;
    }

    /// Appends interleaved frames. Pushing past the declared length fails
    /// without consuming them, so the host can recount and start again. Any
    /// other error leaves the stream unusable.
    pub fn push(self: *PcmStream, interleaved: []const f32) !void {
        try query_cancel.check();
        if (interleaved.len % self.channels != 0) return error.InvalidPcmContract;
        const count = interleaved.len / self.channels;
        if (count > self.frames - self.received) return error.HostAudioLengthMismatch;
        const first = self.received;
        for (0..count) |frame| {
            if (frame % 1024 == 0) try query_cancel.check();
            var sum: f64 = 0;
            for (interleaved[frame * self.channels ..][0..self.channels]) |value| {
                if (!std.math.isFinite(value)) return error.NonFiniteSample;
                sum += value;
            }
            const mono: f32 = @floatCast(sum / @as(f64, @floatFromInt(self.channels)));
            const index = first + frame;
            if (self.fingerprint) |*state| {
                if (state.output_start < state.output_count) try state.mono.append(self.allocator, mono);
            }
            if (self.windows) |*state| {
                for (state.ranges[0..state.count], state.sources[0..state.count], state.rendered[0..state.count]) |range, *source, rendered| {
                    if (rendered == null and index >= range.start and index < range.start + range.count) try source.append(self.allocator, mono);
                }
            }
        }
        self.received += count;
        if (self.windows) |*state| {
            for (0..state.count) |index| {
                if (state.rendered[index] != null or state.sources[index].items.len != state.ranges[index].count) continue;
                const output = try self.allocator.alloc(f32, WINDOW_SAMPLES);
                errdefer self.allocator.free(output);
                try renderWindowFromMono(state.sources[index].items, state.ranges[index].start, self.frames, self.sample_rate, state.destination_frames, state.starts[index], output, weightsOf(state.coefficients));
                state.rendered[index] = output;
                state.sources[index].clearAndFree(self.allocator);
            }
        }
    }

    pub fn complete(self: *const PcmStream) bool {
        return self.received == self.frames;
    }

    /// Writes the next available 16 kHz fingerprint samples, as
    /// `FingerprintReader.next` would. Returns 0 until more frames arrive and
    /// after the timeline ends.
    pub fn nextFingerprint(self: *PcmStream, output: []f32) !usize {
        try query_cancel.check();
        const state = &(self.fingerprint orelse return 0);
        if (output.len == 0 or output.len > FingerprintReader.max_chunk) return error.InvalidWindowSize;
        if (state.output_start == state.output_count) return 0;
        const end = @min(state.output_count, state.output_start + output.len);
        const first = fingerprintChunkStart(state.output_start, self.sample_rate, state.coefficients != null);
        const last = if (end == state.output_count) self.frames else if (state.coefficients == null) end else @min(self.frames, sourceBase(end - 1, self.sample_rate, FINGERPRINT_SAMPLE_RATE) + FILTER_RADIUS + 2);
        if (last > self.received) return 0;
        const mono = state.mono.items[first - state.mono_start .. last - state.mono_start];
        var step = RationalStep.init(state.output_start, self.sample_rate, FINGERPRINT_SAMPLE_RATE);
        for (output[0 .. end - state.output_start], state.output_start..) |*destination, index| {
            if (index % 1024 == 0) try query_cancel.check();
            defer step.advance();
            const value = if (state.coefficients) |table| resampleAt(mono, first, self.frames, step, false, table.weights()) else mono[index - first];
            if (!std.math.isFinite(value)) return error.NonFiniteSample;
            destination.* = int16CompatibilityRoundTrip(value);
        }
        const produced = end - state.output_start;
        state.output_start = end;
        // Later chunks start no earlier, so earlier source frames can go.
        const keep_from = if (end == state.output_count) last else fingerprintChunkStart(end, self.sample_rate, state.coefficients != null);
        const drop = keep_from - state.mono_start;
        if (drop > 0) {
            std.mem.copyForwards(f32, state.mono.items[0 .. state.mono.items.len - drop], state.mono.items[drop..]);
            state.mono.shrinkRetainingCapacity(state.mono.items.len - drop);
            state.mono_start = keep_from;
        }
        return produced;
    }

    /// Iterates rendered windows in `WindowReader.next` order once complete.
    pub fn windowReader(self: *const PcmStream) !RenderedWindows {
        const state = &(self.windows orelse return error.InvalidPcmContract);
        if (!self.complete()) return error.HostAudioLengthMismatch;
        for (state.rendered[0..state.count]) |window| if (window == null) return error.TruncatedAudio;
        return .{ .windows = state.rendered[0..state.count] };
    }

    pub const RenderedWindows = struct {
        windows: []const ?[]f32,
        next_window: usize = 0,

        pub fn next(self: *RenderedWindows, output: []f32) !bool {
            try query_cancel.check();
            if (output.len != WINDOW_SAMPLES) return error.InvalidWindowSize;
            if (self.next_window >= self.windows.len) return false;
            @memcpy(output, self.windows[self.next_window].?);
            self.next_window += 1;
            return true;
        }
    };
};

fn fingerprintChunkStart(output_start: usize, sample_rate: u32, resampled: bool) usize {
    return if (resampled) sourceBase(output_start, sample_rate, FINGERPRINT_SAMPLE_RATE) -| FILTER_RADIUS else output_start;
}

/// Compatibility helper for legacy waveform clients needing a PCM array.
/// Acoustic extraction uses FingerprintReader directly and never calls this.
pub fn decodeFingerprintFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]f32 {
    var reader = try FingerprintReader.initFile(allocator, io, path);
    defer reader.deinit();
    const output = try allocator.alloc(f32, reader.output_count);
    errdefer allocator.free(output);
    var offset: usize = 0;
    while (offset < output.len) offset += try reader.next(output[offset..@min(output.len, offset + FingerprintReader.max_chunk)]);
    var tail: [1]f32 = undefined;
    _ = try reader.next(&tail);
    return output;
}

/// Detects opposite-polarity multichannel cancellation where per-channel RMS
/// energy is strong (`>= 1e-4`) while the averaged mono mix collapses below
/// 10% of the mean per-channel energy. Canonical downmixing remains unchanged
/// until measured relevance justifies a versioned algorithm bump.
pub fn hasPolarityCancellation(interleaved: []const f32, channels: u16) bool {
    if (channels < 2 or interleaved.len < channels or interleaved.len % channels != 0) return false;
    const frames = interleaved.len / channels;
    var mono_energy: f64 = 0;
    var channel_energy: f64 = 0;
    const inv_ch = 1.0 / @as(f64, @floatFromInt(channels));
    for (0..frames) |frame| {
        var sum: f64 = 0;
        for (interleaved[frame * channels ..][0..channels]) |s| {
            if (!std.math.isFinite(s)) continue;
            const v: f64 = s;
            sum += v;
            channel_energy += v * v;
        }
        const m = sum * inv_ch;
        mono_energy += m * m;
    }
    const mean_ch_energy = channel_energy * inv_ch;
    return mean_ch_energy >= 1.0e-4 * @as(f64, @floatFromInt(frames)) and mono_energy < mean_ch_energy * 0.01;
}

/// Streams one open core-decoded file (WAV, Wave64, or AIFF) in bounded mono
/// chunks into a `PcmStream` so fingerprint analysis and CLAP window rendering
/// share one file open and one decode pass without retaining the full timeline.
pub const CoreSharedDecoder = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    file: std.Io.File,
    path: []u8,
    stat: std.Io.File.Stat,
    parsed: Parsed,
    stream: PcmStream,
    mono: []f32,
    scratch: []u8,
    frame_pos: usize = 0,
    fingerprint_limit: ?anyerror = null,

    const CHUNK_FRAMES: usize = 8192;

    pub fn initFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8, need_fingerprint: bool, need_semantic: bool) !CoreSharedDecoder {
        try query_cancel.check();
        var file = try std.Io.Dir.openFileAbsolute(io, path, .{});
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.size > MAX_WAV_BYTES) return error.FileTooLarge;
        const parsed = try parseAudio(.{ .file = .{ .handle = &file, .io = io, .size = stat.size } });
        const frames: usize = @intCast(parsed.frames);
        const fp_limit = if (need_fingerprint) PcmStream.fingerprintLimit(frames, parsed.format.sample_rate) else null;
        const owned_path = try allocator.dupe(u8, path);
        errdefer allocator.free(owned_path);
        var stream = try PcmStream.init(allocator, frames, 1, parsed.format.sample_rate, need_fingerprint and fp_limit == null, need_semantic);
        errdefer stream.deinit();
        const mono = try allocator.alloc(f32, @min(frames, CHUNK_FRAMES));
        errdefer allocator.free(mono);
        const scratch = try allocator.alloc(u8, SCRATCH_BYTES);
        errdefer allocator.free(scratch);
        return .{
            .allocator = allocator,
            .io = io,
            .file = file,
            .path = owned_path,
            .stat = stat,
            .parsed = parsed,
            .stream = stream,
            .mono = mono,
            .scratch = scratch,
            .fingerprint_limit = fp_limit,
        };
    }

    pub fn deinit(self: *CoreSharedDecoder) void {
        self.allocator.free(self.scratch);
        self.allocator.free(self.mono);
        self.stream.deinit();
        self.allocator.free(self.path);
        self.file.close(self.io);
        self.* = undefined;
    }

    /// Reads and pushes one bounded chunk. Returns `false` once every source
    /// frame has been decoded and the file's stat identity re-verified.
    pub fn step(self: *CoreSharedDecoder) !bool {
        try query_cancel.check();
        const total: usize = @intCast(self.parsed.frames);
        if (self.frame_pos >= total) {
            const current = try std.Io.Dir.cwd().statFile(self.io, self.path, .{});
            const after = try self.file.stat(self.io);
            if (current.inode != self.stat.inode or current.size != self.stat.size or current.mtime.nanoseconds != self.stat.mtime.nanoseconds or current.ctime.nanoseconds != self.stat.ctime.nanoseconds or after.size != self.stat.size or after.mtime.nanoseconds != self.stat.mtime.nanoseconds or after.ctime.nanoseconds != self.stat.ctime.nanoseconds) return error.FileChangedDuringScan;
            return false;
        }
        const count = @min(self.mono.len, total - self.frame_pos);
        const chunk = self.mono[0..count];
        try decodeMonoInto(.{ .file = .{ .handle = &self.file, .io = self.io, .size = self.stat.size } }, self.parsed, self.frame_pos, chunk, self.scratch);
        try self.stream.push(chunk);
        self.frame_pos += count;
        return true;
    }
};

fn preprocessInput(allocator: std.mem.Allocator, input: Input) ![]f32 {
    const parsed = try parseAudio(input);
    const dst_frames = try resampledFrameCount(parsed.frames, parsed.format.sample_rate, SAMPLE_RATE);
    if (parsed.format.encoding == .float) try validateFiniteFloatData(allocator, input, parsed);

    const is_short = dst_frames < WINDOW_SAMPLES;
    const dst_start: usize = if (dst_frames > WINDOW_SAMPLES) (dst_frames - WINDOW_SAMPLES) / 2 else 0;

    var source_start: usize = 0;
    var source_count: usize = parsed.frames;
    if (!is_short and parsed.format.sample_rate != SAMPLE_RATE) {
        const first_base = sourceBase(dst_start, parsed.format.sample_rate, SAMPLE_RATE);
        const last_base = sourceBase(dst_start + WINDOW_SAMPLES - 1, parsed.format.sample_rate, SAMPLE_RATE);
        source_start = first_base -| FILTER_RADIUS;
        const wanted_end = @min(parsed.frames, last_base + FILTER_RADIUS + 2);
        source_count = wanted_end - source_start;
    } else if (!is_short and parsed.format.sample_rate == SAMPLE_RATE) {
        source_start = dst_start;
        source_count = WINDOW_SAMPLES;
    }

    const mono = try decodeMonoRange(allocator, input, parsed, source_start, source_count);
    defer allocator.free(mono);
    if (mono.len == 0) return error.EmptyAudio;

    const output = try allocator.alloc(f32, WINDOW_SAMPLES);
    errdefer allocator.free(output);

    if (parsed.format.sample_rate == SAMPLE_RATE) {
        const repeated_samples = if (is_short) (WINDOW_SAMPLES / mono.len) * mono.len else WINDOW_SAMPLES;
        for (output, 0..) |*sample, i| {
            if (i % 1024 == 0) try query_cancel.check();
            const value = if (is_short and i >= repeated_samples) 0 else mono[if (is_short) i % mono.len else i];
            sample.* = int16CompatibilityRoundTrip(value);
        }
        try query_cancel.check();
        return output;
    }

    const coefficients = try makePolyphaseTable(allocator, parsed.format.sample_rate, SAMPLE_RATE);
    defer coefficients.deinit(allocator);
    const repeated_samples = if (is_short) (WINDOW_SAMPLES / dst_frames) * dst_frames else WINDOW_SAMPLES;
    var step = RationalStep.init(dst_start, parsed.format.sample_rate, SAMPLE_RATE);
    for (output, 0..) |*sample, i| {
        if (i % 1024 == 0) try query_cancel.check();
        if (is_short and i >= repeated_samples) {
            sample.* = 0;
            continue;
        }
        const value = if (is_short)
            resampleOne(mono, source_start, parsed.frames, i % dst_frames, parsed.format.sample_rate, SAMPLE_RATE, true, coefficients.weights())
        else
            resampleAt(mono, source_start, parsed.frames, step, false, coefficients.weights());
        if (!is_short) step.advance();
        if (!std.math.isFinite(value)) return error.NonFiniteSample;
        sample.* = int16CompatibilityRoundTrip(value);
    }
    try query_cancel.check();
    return output;
}

fn parseAudio(input: Input) !Parsed {
    return parseAudioWithOptions(input, false);
}

fn parseAudioWithOptions(input: Input, allow_large_header: bool) !Parsed {
    if (input.len() < 12) {
        if (input.len() >= 4) {
            var magic: [4]u8 = undefined;
            try input.readExact(0, &magic);
            if (std.mem.eql(u8, &magic, "RIFF") or std.mem.eql(u8, &magic, "RIFX") or std.mem.eql(u8, &magic, "RF64")) return error.TruncatedWav;
            if (std.mem.eql(u8, &magic, "FORM")) return error.TruncatedAiff;
        }
        return error.TruncatedAudio;
    }
    var header: [12]u8 = undefined;
    try input.readExact(0, &header);
    if (std.mem.eql(u8, header[0..4], "FORM")) {
        if (std.mem.eql(u8, header[8..12], "AIFF") or std.mem.eql(u8, header[8..12], "AIFC")) return parseAiff(input, std.mem.eql(u8, header[8..12], "AIFC"));
        return error.NotWav;
    }
    return parseWave(input, allow_large_header);
}

fn parseAiff(input: Input, compressed: bool) !Parsed {
    var header: [12]u8 = undefined;
    try input.readExact(0, &header);
    const form_end = @as(u64, readInt(u32, header[4..8], .big)) + 8;
    if (form_end > input.len()) return error.TruncatedAiff;
    var pos: u64 = 12;
    var format: ?Format = null;
    var sample_endian: std.builtin.Endian = .big;
    var declared_frames: ?usize = null;
    var data_offset: ?u64 = null;
    var data_size: u64 = 0;
    while (pos < form_end) {
        if (form_end - pos < 8) return error.MalformedAiff;
        var chunk_header: [8]u8 = undefined;
        try input.readExact(pos, &chunk_header);
        pos += 8;
        const chunk_size: u64 = readInt(u32, chunk_header[4..8], .big);
        const chunk_end = std.math.add(u64, pos, chunk_size) catch return error.MalformedAiff;
        const padded_end = std.math.add(u64, chunk_end, chunk_size & 1) catch return error.MalformedAiff;
        if (padded_end > form_end) return error.TruncatedAiff;
        if (std.mem.eql(u8, chunk_header[0..4], "COMM")) {
            if (format != null or chunk_size < 18) return error.MalformedAiff;
            var comm: [22]u8 = undefined;
            const amount: usize = @intCast(@min(chunk_size, comm.len));
            try input.readExact(pos, comm[0..amount]);
            const channels = readInt(u16, comm[0..2], .big);
            const frames_raw = readInt(u32, comm[2..6], .big);
            const bits = readInt(u16, comm[6..8], .big);
            const rate = try decodeExtendedRate(comm[8..18]);
            if (channels == 0 or channels > MAX_CHANNELS) return error.UnsupportedChannelCount;
            const bytes_per_sample: u16 = switch (bits) {
                8 => 1,
                16 => 2,
                24 => 3,
                32 => 4,
                else => return error.UnsupportedBitDepth,
            };
            if (compressed) {
                if (chunk_size < 22) return error.MalformedAiff;
                if (std.mem.eql(u8, comm[18..22], "sowt")) sample_endian = .little else if (!std.mem.eql(u8, comm[18..22], "NONE") and !std.mem.eql(u8, comm[18..22], "twos")) return error.UnsupportedEncoding;
            }
            const block_alignment = std.math.mul(u16, channels, bytes_per_sample) catch return error.MalformedAiff;
            format = .{ .encoding = .pcm, .channels = channels, .sample_rate = rate, .block_align = block_alignment, .container_bits = bits, .valid_bits = bits, .unsigned_pcm8 = false };
            declared_frames = frames_raw;
        } else if (std.mem.eql(u8, chunk_header[0..4], "SSND")) {
            if (data_offset != null or chunk_size < 8) return error.MalformedAiff;
            var ssnd: [8]u8 = undefined;
            try input.readExact(pos, &ssnd);
            const offset = readInt(u32, ssnd[0..4], .big);
            if (@as(u64, offset) > chunk_size - 8) return error.TruncatedAiff;
            data_offset = pos + 8 + offset;
            data_size = chunk_size - 8 - offset;
        }
        pos = padded_end;
    }
    const fmt = format orelse return error.MissingFormatChunk;
    const frames = declared_frames orelse return error.MissingFormatChunk;
    const offset = data_offset orelse return error.MissingDataChunk;
    const required = std.math.mul(u64, frames, fmt.block_align) catch return error.AudioTooLarge;
    if (frames == 0 or required == 0) return error.EmptyAudio;
    if (required > data_size) return error.TruncatedAiff;
    return .{ .endian = sample_endian, .format = fmt, .data_offset = offset, .data_size = required, .frames = frames };
}

fn decodeExtendedRate(bytes: []const u8) !u32 {
    const exponent_word = readInt(u16, bytes[0..2], .big);
    if ((exponent_word & 0x8000) != 0) return error.UnsupportedSampleRate;
    const exponent = exponent_word & 0x7fff;
    const mantissa = readInt(u64, bytes[2..10], .big);
    if (exponent == 0 or exponent == 0x7fff or mantissa == 0) return error.UnsupportedSampleRate;
    const value = std.math.ldexp(@as(f64, @floatFromInt(mantissa)), @as(i32, exponent) - 16383 - 63);
    if (!std.math.isFinite(value) or value < 1 or value > MAX_SAMPLE_RATE) return error.UnsupportedSampleRate;
    const rounded = @round(value);
    if (@abs(value - rounded) > 0.001) return error.UnsupportedSampleRate;
    return @intFromFloat(rounded);
}

/// RIFF/RIFX/RF64/Wave64 WAVE: walks the chunks, then validates `fmt `/`data`.
fn parseWave(input: Input, allow_large_header: bool) !Parsed {
    var walker = try waveWalker(input);
    if (!allow_large_header and (walker.is_rf64 or walker.end > MAX_WAV_BYTES)) return if (walker.is_rf64) error.NotWav else error.FileTooLarge;
    var format: ?Format = null;
    var data: ?wav_chunks.Chunk = null;
    while (try mapWalk(walker.next(input))) |chunk| {
        if (!allow_large_header and chunk.size > MAX_CHUNK_BYTES) return error.ChunkTooLarge;
        if (chunk.is("fmt ")) {
            if (format != null) return error.DuplicateFormatChunk;
            format = try parseFormat(input, chunk.payload, chunk.size, walker.endian);
        } else if (chunk.is("data")) {
            if (data != null) return error.MultipleDataChunks;
            data = chunk;
        }
    }
    return finishWave(walker.endian, format orelse return error.MissingFormatChunk, data);
}

fn waveWalker(input: Input) !wav_chunks.Walker {
    var prefix: [wav_chunks.PREFIX_LEN]u8 = undefined;
    const prefix_len: usize = @intCast(@min(input.len(), prefix.len));
    try input.readExact(0, prefix[0..prefix_len]);
    return wav_chunks.Walker.init(prefix[0..prefix_len], input.len()) catch |err| walkError(err);
}

fn mapWalk(result: anytype) !@typeInfo(@TypeOf(result)).error_union.payload {
    return result catch |err| switch (err) {
        error.NotWave, error.TruncatedHeader, error.MalformedHeader, error.TruncatedChunk, error.MalformedChunk => |walk| walkError(walk),
        else => |other| other,
    };
}

fn walkError(err: wav_chunks.Error) error{ NotWav, TruncatedWav, MalformedRiff, TruncatedChunk, MalformedChunk } {
    return switch (err) {
        error.NotWave => error.NotWav,
        error.TruncatedHeader => error.TruncatedWav,
        error.MalformedHeader => error.MalformedRiff,
        error.TruncatedChunk => error.TruncatedChunk,
        error.MalformedChunk => error.MalformedChunk,
    };
}

fn finishWave(endian: std.builtin.Endian, fmt: Format, data: ?wav_chunks.Chunk) !Parsed {
    const chunk = data orelse return error.MissingDataChunk;
    if (chunk.size == 0) return error.EmptyAudio;
    if (chunk.size % fmt.block_align != 0) return error.PartialAudioFrame;
    const frames_u64 = chunk.size / fmt.block_align;
    if (frames_u64 > std.math.maxInt(usize)) return error.AudioTooLarge;
    return .{ .endian = endian, .format = fmt, .data_offset = chunk.payload, .data_size = chunk.size, .frames = @intCast(frames_u64) };
}

/// `headerInfo` from the `fmt `/`data` chunks a metadata walk already found,
/// so scanning walks each WAV's chunk list once. Null when the walk was
/// incomplete or ambiguous; use `headerInfo` then.
pub fn headerInfoFromChunks(reader: audio_file.Reader, chunks: wav_chunks.AudioChunks) !?HeaderInfo {
    if (!chunks.complete or chunks.duplicate) return null;
    const format_chunk = chunks.format orelse return null;
    const input: Input = .{ .file = reader };
    const parsed = try finishWave(chunks.endian, try parseFormat(input, format_chunk.payload, format_chunk.size, chunks.endian), chunks.data);
    return headerInfoFromParsed(parsed);
}

fn parseFormat(input: Input, offset: u64, size: u64, endian: std.builtin.Endian) !Format {
    if (size < 16) return error.MalformedFormat;
    var bytes: [40]u8 = undefined;
    const read_len: usize = @intCast(@min(size, bytes.len));
    try input.readExact(offset, bytes[0..read_len]);

    const tag = readInt(u16, bytes[0..2], endian);
    const channels = readInt(u16, bytes[2..4], endian);
    const sample_rate = readInt(u32, bytes[4..8], endian);
    const byte_rate = readInt(u32, bytes[8..12], endian);
    const block_align = readInt(u16, bytes[12..14], endian);
    const container_bits = readInt(u16, bytes[14..16], endian);
    if (channels == 0 or channels > MAX_CHANNELS) return error.UnsupportedChannelCount;
    if (sample_rate == 0 or sample_rate > MAX_SAMPLE_RATE) return error.UnsupportedSampleRate;

    var encoding: Encoding = switch (tag) {
        1 => .pcm,
        3 => .float,
        0xfffe => undefined,
        else => return error.UnsupportedEncoding,
    };
    var valid_bits = container_bits;

    if (size > 16) {
        if (size < 18) return error.MalformedFormat;
        const cb_size = readInt(u16, bytes[16..18], endian);
        if (@as(u64, cb_size) + 18 > size) return error.MalformedFormat;
        if (tag == 0xfffe) {
            if (size < 40 or cb_size < 22) return error.MalformedExtensibleFormat;
            valid_bits = readInt(u16, bytes[18..20], endian);
            const guid = bytes[24..40];
            if (subFormatIs(guid, endian, 1)) {
                encoding = .pcm;
            } else if (subFormatIs(guid, endian, 3)) {
                encoding = .float;
            } else {
                return error.UnsupportedEncoding;
            }
        }
    } else if (tag == 0xfffe) {
        return error.MalformedExtensibleFormat;
    }

    const bytes_per_sample: u16 = switch (encoding) {
        .pcm => switch (container_bits) {
            8 => 1,
            16 => 2,
            24 => 3,
            32 => 4,
            else => return error.UnsupportedBitDepth,
        },
        .float => switch (container_bits) {
            32 => 4,
            64 => 8,
            else => return error.UnsupportedBitDepth,
        },
    };
    if (encoding == .float and valid_bits != container_bits) return error.UnsupportedValidBits;
    if (valid_bits == 0 or valid_bits > container_bits) return error.UnsupportedValidBits;
    if (encoding == .pcm and container_bits == 8 and valid_bits != 8) return error.UnsupportedValidBits;

    const expected_align = std.math.mul(u16, channels, bytes_per_sample) catch return error.MalformedFormat;
    if (block_align != expected_align) return error.MalformedFormat;
    const expected_rate = std.math.mul(u64, sample_rate, block_align) catch return error.MalformedFormat;
    if (byte_rate != expected_rate) return error.MalformedFormat;

    return .{
        .encoding = encoding,
        .channels = channels,
        .sample_rate = sample_rate,
        .block_align = block_align,
        .container_bits = container_bits,
        .valid_bits = valid_bits,
    };
}

fn subFormatIs(guid: []const u8, endian: std.builtin.Endian, tag: u32) bool {
    const tail = [_]u8{ 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 };
    return readInt(u32, guid[0..4], endian) == tag and std.mem.eql(u8, guid[4..16], &tail);
}

/// Semantic windows decode only part of a long file, but a non-finite sample
/// anywhere still rejects it: fingerprints and host-decoded `PcmStream` input
/// see the whole timeline and reject it, and the same PCM must give the same
/// outcome on every path. This is the one extra full read, for float files only.
fn validateFiniteFloatData(allocator: std.mem.Allocator, input: Input, parsed: Parsed) !void {
    const scratch = try allocator.alloc(u8, SCRATCH_BYTES);
    defer allocator.free(scratch);
    const sample_bytes: usize = parsed.format.container_bits / 8;
    var offset = parsed.data_offset;
    var left = parsed.data_size;
    while (left > 0) {
        const amount: usize = @intCast(@min(left, scratch.len - (scratch.len % sample_bytes)));
        try input.readExact(offset, scratch[0..amount]);
        var pos: usize = 0;
        while (pos < amount) : (pos += sample_bytes) {
            if (pos % (1024 * sample_bytes) == 0) try query_cancel.check();
            const value = decodeFloat(scratch[pos .. pos + sample_bytes], parsed.endian, parsed.format.container_bits);
            if (!std.math.isFinite(value)) return error.NonFiniteSample;
        }
        offset += amount;
        left -= amount;
    }
}

fn decodeMonoRange(allocator: std.mem.Allocator, input: Input, parsed: Parsed, first_frame: usize, frame_count: usize) ![]f32 {
    const output = try allocator.alloc(f32, frame_count);
    errdefer allocator.free(output);
    const scratch = try allocator.alloc(u8, SCRATCH_BYTES);
    defer allocator.free(scratch);
    try decodeMonoInto(input, parsed, first_frame, output, scratch);
    return output;
}

fn decodeMonoInto(input: Input, parsed: Parsed, first_frame: usize, output: []f32, scratch: []u8) !void {
    if (first_frame > parsed.frames or output.len > parsed.frames - first_frame) return error.InvalidFrameRange;
    const frame_bytes: usize = parsed.format.block_align;
    const frames_per_block = scratch.len / frame_bytes;
    if (frames_per_block == 0) return error.InvalidFrameRange;
    var done: usize = 0;
    while (done < output.len) {
        const count = @min(output.len - done, frames_per_block);
        const amount = count * frame_bytes;
        const frame_offset = std.math.mul(u64, first_frame + done, frame_bytes) catch return error.AudioTooLarge;
        const offset = std.math.add(u64, parsed.data_offset, frame_offset) catch return error.AudioTooLarge;
        try input.readExact(offset, scratch[0..amount]);
        const pcm_scale: f64 = if (parsed.format.encoding != .float and parsed.format.container_bits != 8)
            std.math.pow(f64, 2.0, @floatFromInt(parsed.format.valid_bits - 1))
        else
            1.0;
        for (0..count) |frame_index| {
            if (frame_index % 1024 == 0) try query_cancel.check();
            const frame = scratch[frame_index * frame_bytes ..][0..frame_bytes];
            var sum: f64 = 0;
            const sample_bytes: usize = parsed.format.container_bits / 8;
            for (0..parsed.format.channels) |channel| {
                const start: usize = @as(usize, channel) * sample_bytes;
                const value = decodeSample(frame[start .. start + sample_bytes], parsed.endian, parsed.format, pcm_scale);
                if (!std.math.isFinite(value)) return error.NonFiniteSample;
                sum += value;
            }
            const mono: f32 = @floatCast(sum / @as(f64, @floatFromInt(parsed.format.channels)));
            if (!std.math.isFinite(mono)) return error.NonFiniteSample;
            output[done + frame_index] = mono;
        }
        done += count;
    }
}

fn decodeSample(bytes: []const u8, endian: std.builtin.Endian, format: Format, pcm_scale: f64) f64 {
    if (format.encoding == .float) return decodeFloat(bytes, endian, format.container_bits);
    if (format.container_bits == 8) {
        return if (format.unsigned_pcm8)
            (@as(f64, @floatFromInt(bytes[0])) - 128.0) / 128.0
        else
            @as(f64, @floatFromInt(@as(i8, @bitCast(bytes[0])))) / 128.0;
    }

    const raw: i64 = switch (format.container_bits) {
        16 => readInt(i16, bytes[0..2], endian),
        24 => decodeI24(bytes[0..3], endian),
        32 => readInt(i32, bytes[0..4], endian),
        else => unreachable,
    };
    const unused: u6 = @intCast(format.container_bits - format.valid_bits);
    const value = raw >> unused;
    return @as(f64, @floatFromInt(value)) / pcm_scale;
}

fn decodeFloat(bytes: []const u8, endian: std.builtin.Endian, bits: u16) f64 {
    return switch (bits) {
        32 => @as(f64, @floatCast(@as(f32, @bitCast(readInt(u32, bytes[0..4], endian))))),
        64 => @as(f64, @bitCast(readInt(u64, bytes[0..8], endian))),
        else => unreachable,
    };
}

fn decodeI24(bytes: []const u8, endian: std.builtin.Endian) i32 {
    const unsigned: u32 = if (endian == .little)
        @as(u32, bytes[0]) | (@as(u32, bytes[1]) << 8) | (@as(u32, bytes[2]) << 16)
    else
        (@as(u32, bytes[0]) << 16) | (@as(u32, bytes[1]) << 8) | @as(u32, bytes[2]);
    return if ((unsigned & 0x800000) != 0)
        @as(i32, @bitCast(unsigned | 0xff000000))
    else
        @intCast(unsigned);
}

fn resampledFrameCount(frames: usize, source_rate: u32, destination_rate: u32) !usize {
    const numerator = @as(u128, frames) * destination_rate + source_rate / 2;
    const result = @max(@as(u128, 1), numerator / source_rate);
    if (result > std.math.maxInt(usize)) return error.AudioTooLarge;
    return @intCast(result);
}

fn sourceBase(dst_index: usize, source_rate: u32, destination_rate: u32) usize {
    return @intCast((@as(u128, dst_index) * source_rate) / destination_rate);
}

const POLYPHASE_TABLE_LEN = (FILTER_PHASES + 1) * FILTER_TAPS;

/// Resampler weights. Common rate pairs share one immutable process-lifetime
/// table; a table is owned only once the shared set is full, so arbitrary
/// header rates cannot grow memory without bound.
const Polyphase = union(enum) {
    shared: *const [POLYPHASE_TABLE_LEN]f32,
    owned: []f32,

    fn weights(self: Polyphase) []const f32 {
        return switch (self) {
            .shared => |table| table,
            .owned => |table| table,
        };
    }

    fn deinit(self: Polyphase, allocator: std.mem.Allocator) void {
        if (self == .owned) allocator.free(self.owned);
    }
};

fn weightsOf(table: ?Polyphase) ?[]const f32 {
    return if (table) |value| value.weights() else null;
}

const SharedTable = struct { source_rate: u32, destination_rate: u32, weights: *const [POLYPHASE_TABLE_LEN]f32 };
// Sixteen pairs (about 2 MiB) cover common SFX rates at both destinations.
var shared_tables: [16]SharedTable = undefined;
var shared_table_count: usize = 0;
var shared_tables_mutex: @import("sync.zig").Mutex = .{};

fn sharedTableLocked(source_rate: u32, destination_rate: u32) ?*const [POLYPHASE_TABLE_LEN]f32 {
    for (shared_tables[0..shared_table_count]) |entry| {
        if (entry.source_rate == source_rate and entry.destination_rate == destination_rate) return entry.weights;
    }
    return null;
}

fn makePolyphaseTable(allocator: std.mem.Allocator, source_rate: u32, destination_rate: u32) !Polyphase {
    shared_tables_mutex.lock();
    const cached = sharedTableLocked(source_rate, destination_rate);
    shared_tables_mutex.unlock();
    if (cached) |table| {
        try query_cancel.check();
        return .{ .shared = table };
    }
    const table = try allocator.alloc(f32, POLYPHASE_TABLE_LEN);
    errdefer allocator.free(table);
    const cutoff: f64 = @min(1.0, @as(f64, @floatFromInt(destination_rate)) / @as(f64, @floatFromInt(source_rate))) * 0.94;
    for (0..FILTER_PHASES + 1) |phase| {
        if (phase % 32 == 0) try query_cancel.check();
        const fraction = @as(f64, @floatFromInt(phase)) / FILTER_PHASES;
        var sum: f64 = 0;
        for (0..FILTER_TAPS) |tap| {
            const relative_index: isize = @as(isize, @intCast(tap)) - @as(isize, FILTER_RADIUS) + 1;
            const distance = @as(f64, @floatFromInt(relative_index)) - fraction;
            const x = std.math.pi * cutoff * distance;
            const sinc = if (@abs(x) < 1.0e-12) 1.0 else @sin(x) / x;
            const window_x = std.math.pi * distance / FILTER_RADIUS;
            const window = 0.42 + 0.5 * @cos(window_x) + 0.08 * @cos(2.0 * window_x);
            const weight = cutoff * sinc * window;
            table[phase * FILTER_TAPS + tap] = @floatCast(weight);
            sum += weight;
        }
        if (!std.math.isFinite(sum) or @abs(sum) < 1.0e-12) return error.ResamplerFailure;
        for (table[phase * FILTER_TAPS ..][0..FILTER_TAPS]) |*weight| {
            weight.* = @floatCast(@as(f64, weight.*) / sum);
        }
    }
    shared_tables_mutex.lock();
    defer shared_tables_mutex.unlock();
    if (sharedTableLocked(source_rate, destination_rate)) |shared| {
        allocator.free(table);
        return .{ .shared = shared };
    }
    if (shared_table_count == shared_tables.len) return .{ .owned = table };
    const stored = std.heap.page_allocator.create([POLYPHASE_TABLE_LEN]f32) catch return .{ .owned = table };
    @memcpy(stored, table);
    allocator.free(table);
    shared_tables[shared_table_count] = .{ .source_rate = source_rate, .destination_rate = destination_rate, .weights = stored };
    shared_table_count += 1;
    return .{ .shared = stored };
}

/// Source position `dst_index * source_rate / destination_rate` as a whole
/// frame and remainder. `advance` steps to the next destination sample exactly,
/// so consecutive samples avoid a 128-bit division each.
const RationalStep = struct {
    base: usize,
    remainder: u64,
    whole: usize,
    fraction: u64,
    destination_rate: u64,

    fn init(dst_index: usize, source_rate: u32, destination_rate: u32) RationalStep {
        const numerator = @as(u128, dst_index) * source_rate;
        return .{
            .base = @intCast(numerator / destination_rate),
            .remainder = @intCast(numerator % destination_rate),
            .whole = source_rate / destination_rate,
            .fraction = source_rate % destination_rate,
            .destination_rate = destination_rate,
        };
    }

    fn advance(self: *RationalStep) void {
        self.base += self.whole;
        self.remainder += self.fraction;
        if (self.remainder >= self.destination_rate) {
            self.remainder -= self.destination_rate;
            self.base += 1;
        }
    }
};

fn resampleOne(
    source: []const f32,
    source_start: usize,
    total_frames: usize,
    dst_index: usize,
    source_rate: u32,
    destination_rate: u32,
    wrap: bool,
    coefficients: []const f32,
) f32 {
    return resampleAt(source, source_start, total_frames, RationalStep.init(dst_index, source_rate, destination_rate), wrap, coefficients);
}

fn resampleAt(
    source: []const f32,
    source_start: usize,
    total_frames: usize,
    position: RationalStep,
    wrap: bool,
    coefficients: []const f32,
) f32 {
    const destination_rate = position.destination_rate;
    const base: isize = @intCast(position.base);
    const remainder = position.remainder;
    const phase: usize = @intCast((remainder * FILTER_PHASES + destination_rate / 2) / destination_rate);
    const weights = coefficients[phase * FILTER_TAPS ..][0..FILTER_TAPS];
    var sum: f64 = 0;
    for (weights, 0..) |weight, tap| {
        const relative: isize = @as(isize, @intCast(tap)) - @as(isize, FILTER_RADIUS) + 1;
        var index = base + relative;
        if (wrap) {
            const count: isize = @intCast(total_frames);
            index = @mod(index, count);
        } else {
            index = std.math.clamp(index, 0, @as(isize, @intCast(total_frames - 1)));
        }
        const local: usize = @intCast(index - @as(isize, @intCast(source_start)));
        sum += @as(f64, source[local]) * weight;
    }
    return @floatCast(sum);
}

fn int16CompatibilityRoundTrip(value: f32) f32 {
    const clamped = std.math.clamp(value, -1.0, 1.0);
    const quantized: i16 = @intFromFloat(@trunc(clamped * 32767.0));
    return @as(f32, @floatFromInt(quantized)) / 32767.0;
}

fn readInt(comptime T: type, bytes: []const u8, endian: std.builtin.Endian) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], endian);
}

const TestWavConfig = struct {
    encoding: Encoding,
    bits: u16,
    channels: u16 = 1,
    rate: u32 = SAMPLE_RATE,
    endian: std.builtin.Endian = .little,
    extensible: bool = false,
    odd_junk: bool = false,
};

fn makeTestWav(allocator: std.mem.Allocator, config: TestWavConfig, samples: []const f64) ![]u8 {
    if (samples.len % config.channels != 0) return error.InvalidTestSamples;
    const sample_bytes: usize = config.bits / 8;
    const data_size = samples.len * sample_bytes;
    const fmt_size: usize = if (config.extensible) 40 else 16;
    const junk_total: usize = if (config.odd_junk) 12 else 0; // 8 + 3 + one pad byte
    const total = 12 + junk_total + 8 + fmt_size + 8 + data_size + (data_size & 1);
    const wav = try allocator.alloc(u8, total);
    errdefer allocator.free(wav);
    @memset(wav, 0);
    @memcpy(wav[0..4], if (config.endian == .little) "RIFF" else "RIFX");
    putInt(u32, wav[4..8], @intCast(total - 8), config.endian);
    @memcpy(wav[8..12], "WAVE");
    var pos: usize = 12;
    if (config.odd_junk) {
        @memcpy(wav[pos .. pos + 4], "JUNK");
        putInt(u32, wav[pos + 4 .. pos + 8], 3, config.endian);
        @memcpy(wav[pos + 8 .. pos + 11], "odd");
        pos += 12;
    }
    @memcpy(wav[pos .. pos + 4], "fmt ");
    putInt(u32, wav[pos + 4 .. pos + 8], @intCast(fmt_size), config.endian);
    const fmt = wav[pos + 8 ..][0..fmt_size];
    const tag: u16 = if (config.extensible) 0xfffe else if (config.encoding == .pcm) 1 else 3;
    const block_align: u16 = @intCast(config.channels * sample_bytes);
    putInt(u16, fmt[0..2], tag, config.endian);
    putInt(u16, fmt[2..4], config.channels, config.endian);
    putInt(u32, fmt[4..8], config.rate, config.endian);
    putInt(u32, fmt[8..12], config.rate * block_align, config.endian);
    putInt(u16, fmt[12..14], block_align, config.endian);
    putInt(u16, fmt[14..16], config.bits, config.endian);
    if (config.extensible) {
        putInt(u16, fmt[16..18], 22, config.endian);
        putInt(u16, fmt[18..20], config.bits, config.endian);
        putInt(u32, fmt[20..24], 0, config.endian);
        putInt(u32, fmt[24..28], if (config.encoding == .pcm) 1 else 3, config.endian);
        @memcpy(fmt[28..40], &[_]u8{ 0x00, 0x00, 0x10, 0x00, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 });
    }
    pos += 8 + fmt_size;
    @memcpy(wav[pos .. pos + 4], "data");
    putInt(u32, wav[pos + 4 .. pos + 8], @intCast(data_size), config.endian);
    pos += 8;
    for (samples, 0..) |sample, i| {
        encodeTestSample(wav[pos + i * sample_bytes ..][0..sample_bytes], sample, config);
    }
    return wav;
}

fn encodeTestSample(dest: []u8, value: f64, config: TestWavConfig) void {
    if (config.encoding == .float) {
        if (config.bits == 32) {
            putInt(u32, dest, @bitCast(@as(f32, @floatCast(value))), config.endian);
        } else {
            putInt(u64, dest, @bitCast(value), config.endian);
        }
        return;
    }
    if (config.bits == 8) {
        const scaled = std.math.clamp(value, -1.0, 127.0 / 128.0) * 128.0 + 128.0;
        dest[0] = @intFromFloat(@round(scaled));
        return;
    }
    const scale = std.math.pow(f64, 2.0, @floatFromInt(config.bits - 1));
    const maximum = (scale - 1.0) / scale;
    const integer: i64 = @intFromFloat(@round(std.math.clamp(value, -1.0, maximum) * scale));
    switch (config.bits) {
        16 => putInt(i16, dest, @intCast(integer), config.endian),
        24 => {
            const raw: u24 = @bitCast(@as(i24, @intCast(integer)));
            if (config.endian == .little) {
                dest[0] = @truncate(raw);
                dest[1] = @truncate(raw >> 8);
                dest[2] = @truncate(raw >> 16);
            } else {
                dest[0] = @truncate(raw >> 16);
                dest[1] = @truncate(raw >> 8);
                dest[2] = @truncate(raw);
            }
        },
        32 => putInt(i32, dest, @intCast(integer), config.endian),
        else => unreachable,
    }
}

fn putInt(comptime T: type, dest: []u8, value: T, endian: std.builtin.Endian) void {
    std.mem.writeInt(T, dest[0..@sizeOf(T)], value, endian);
}

fn expectNear(expected: f32, actual: f32, tolerance: f32) !void {
    try std.testing.expectApproxEqAbs(expected, actual, tolerance);
}

test "explicit windows and energy bins preserve canonical decoding" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const samples = try allocator.alloc(f64, 8003);
    defer allocator.free(samples);
    @memset(samples, 0.5);
    const wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32, .rate = 8000 }, samples);
    defer allocator.free(wav);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "energy.wav", .data = wav });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "energy.wav", allocator);
    defer allocator.free(path);
    var reader = try WindowReader.initFile(allocator, std.testing.io, path);
    defer reader.deinit();
    var bins: [7]f64 = undefined;
    try reader.energyBins(&bins);
    for (bins) |bin| try std.testing.expectApproxEqAbs(@as(f64, 0.25), bin, 1e-12);
    const planned = try allocator.alloc(f32, WINDOW_SAMPLES);
    defer allocator.free(planned);
    const sequential = try allocator.alloc(f32, WINDOW_SAMPLES);
    defer allocator.free(sequential);
    try reader.readAt(0, planned);
    try std.testing.expectEqual(@as(usize, 0), reader.next_window);
    try std.testing.expect(try reader.next(sequential));
    try std.testing.expectEqualSlices(f32, planned, sequential);
    try std.testing.expectError(error.InvalidFrameRange, reader.readAt(1, planned));
    try std.testing.expectError(error.InvalidEnergyBins, reader.energyBins(&.{}));
}

test "PCM, IEEE float, extensible, and RIFX encodings preprocess deterministically" {
    const allocator = std.testing.allocator;
    const configs = [_]TestWavConfig{
        .{ .encoding = .pcm, .bits = 8 },
        .{ .encoding = .pcm, .bits = 16 },
        .{ .encoding = .pcm, .bits = 24 },
        .{ .encoding = .pcm, .bits = 32 },
        .{ .encoding = .float, .bits = 32 },
        .{ .encoding = .float, .bits = 64 },
        .{ .encoding = .pcm, .bits = 24, .extensible = true },
        .{ .encoding = .float, .bits = 32, .extensible = true },
        .{ .encoding = .pcm, .bits = 16, .endian = .big },
        .{ .encoding = .float, .bits = 64, .endian = .big },
    };
    for (configs) |config| {
        const wav = try makeTestWav(allocator, config, &.{ 0.25, -0.5 });
        defer allocator.free(wav);
        const output = try preprocessWavBytes(allocator, wav);
        defer allocator.free(output);
        try std.testing.expectEqual(@as(usize, WINDOW_SAMPLES), output.len);
        try expectNear(0.25, output[0], 0.008);
        try expectNear(-0.5, output[1], 0.0001);
        try std.testing.expectEqual(output[0], output[2]);
    }
}

test "Wave64 decodes like the same RIFF/WAVE payload" {
    const allocator = std.testing.allocator;
    const samples = [_]f64{ 0.5, -0.25, 0.125, -0.5, 0.75, 0 };
    for ([_]TestWavConfig{ .{ .encoding = .pcm, .bits = 24, .channels = 2, .rate = 44_100 }, .{ .encoding = .float, .bits = 32, .extensible = true }, .{ .encoding = .pcm, .bits = 16, .odd_junk = true } }) |config| {
        const wav = try makeTestWav(allocator, config, &samples);
        defer allocator.free(wav);
        const w64 = try wave64.fromRiff(allocator, wav);
        defer allocator.free(w64);
        const expected = try preprocessWavBytes(allocator, wav);
        defer allocator.free(expected);
        const actual = try preprocessWavBytes(allocator, w64);
        defer allocator.free(actual);
        try std.testing.expectEqualSlices(f32, expected, actual);
        const riff_parsed = try parseAudioWithOptions(.{ .bytes = wav }, true);
        const w64_parsed = try parseAudioWithOptions(.{ .bytes = w64 }, true);
        try std.testing.expectEqual(riff_parsed.frames, w64_parsed.frames);
        try std.testing.expectEqual(riff_parsed.format, w64_parsed.format);
    }
    const wav = try makeTestWav(allocator, .{ .encoding = .pcm, .bits = 16 }, &samples);
    defer allocator.free(wav);
    const w64 = try wave64.fromRiff(allocator, wav);
    defer allocator.free(w64);
    // A declared length past the file end is truncation, not a shorter file.
    std.mem.writeInt(u64, w64[16..24], w64.len + 8, .little);
    try std.testing.expectError(error.TruncatedWav, preprocessWavBytes(allocator, w64));
    std.mem.writeInt(u64, w64[16..24], w64.len, .little);
    std.mem.writeInt(u64, w64[wave64.HEADER_LEN + 16 ..][0..8], 4, .little);
    try std.testing.expectError(error.TruncatedChunk, preprocessWavBytes(allocator, w64));
}

test "channel averaging and odd chunk and data padding are handled" {
    const allocator = std.testing.allocator;
    const stereo = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32, .channels = 2 }, &.{ 0.75, -0.25, -0.5, 0.25 });
    defer allocator.free(stereo);
    const downmixed = try preprocessWavBytes(allocator, stereo);
    defer allocator.free(downmixed);
    try expectNear(0.25, downmixed[0], 0.0001);
    try expectNear(-0.125, downmixed[1], 0.0001);

    const odd = try makeTestWav(allocator, .{ .encoding = .pcm, .bits = 8, .odd_junk = true }, &.{ 0.0, 0.25, -0.5 });
    defer allocator.free(odd);
    const padded = try preprocessWavBytes(allocator, odd);
    defer allocator.free(padded);
    try expectNear(0.0, padded[0], 0.0001);
    try expectNear(0.25, padded[1], 0.008);
    try expectNear(-0.5, padded[2], 0.0001);
}

test "malformed and truncated WAV structures are rejected" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.TruncatedWav, preprocessWavBytes(allocator, "RIFF"));
    try std.testing.expectError(error.NotWav, preprocessWavBytes(allocator, "NOPE\x04\x00\x00\x00WAVE"));

    const good = try makeTestWav(allocator, .{ .encoding = .pcm, .bits = 16 }, &.{0.0});
    defer allocator.free(good);
    const truncated = try allocator.dupe(u8, good);
    defer allocator.free(truncated);
    putInt(u32, truncated[4..8], @intCast(truncated.len + 100), .little);
    try std.testing.expectError(error.TruncatedWav, preprocessWavBytes(allocator, truncated));

    const bad_data = try allocator.dupe(u8, good);
    defer allocator.free(bad_data);
    putInt(u32, bad_data[40..44], 1, .little);
    try std.testing.expectError(error.PartialAudioFrame, preprocessWavBytes(allocator, bad_data));

    const oversized_chunk = try allocator.dupe(u8, good);
    defer allocator.free(oversized_chunk);
    putInt(u32, oversized_chunk[40..44], 100, .little);
    try std.testing.expectError(error.TruncatedChunk, preprocessWavBytes(allocator, oversized_chunk));

    const odd = try makeTestWav(allocator, .{ .encoding = .pcm, .bits = 8 }, &.{0.0});
    defer allocator.free(odd);
    try std.testing.expectError(error.TruncatedWav, preprocessWavBytes(allocator, odd[0 .. odd.len - 1]));
}

test "nonfinite and zero-frame audio are rejected" {
    const allocator = std.testing.allocator;
    const wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32 }, &.{ 0.0, std.math.nan(f64), 0.5 });
    defer allocator.free(wav);
    try std.testing.expectError(error.NonFiniteSample, preprocessWavBytes(allocator, wav));

    const empty = try makeTestWav(allocator, .{ .encoding = .pcm, .bits = 16 }, &.{});
    defer allocator.free(empty);
    try std.testing.expectError(error.EmptyAudio, preprocessWavBytes(allocator, empty));
}

test "file API streams the same preprocessing result" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const wav = try makeTestWav(allocator, .{ .encoding = .pcm, .bits = 16 }, &.{0.25});
    defer allocator.free(wav);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "sample.wav", .data = wav });
    const root = try tmp.dir.realPathFileAlloc(io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fmt.allocPrint(allocator, "{s}/sample.wav", .{root});
    defer allocator.free(path);
    const output = try preprocessFile(allocator, io, path);
    defer allocator.free(output);
    try expectNear(0.25, output[0], 0.0001);
    try std.testing.expectEqual(@as(usize, WINDOW_SAMPLES), output.len);
}

test "short input repeats whole waveforms then zero pads the remainder" {
    const allocator = std.testing.allocator;
    const wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32 }, &.{ 0.125, -0.25, 0.5 });
    defer allocator.free(wav);
    const output = try preprocessWavBytes(allocator, wav);
    defer allocator.free(output);
    for (0..12) |i| try expectNear(@as([3]f32, .{ 0.125, -0.25, 0.5 })[i % 3], output[i], 0.0001);
    // 480000 is divisible by three, so no zero tail is needed here.
    try std.testing.expectEqual(output[WINDOW_SAMPLES - 1], output[(WINDOW_SAMPLES - 1) % 3]);

    const four = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32 }, &.{ 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7 });
    defer allocator.free(four);
    const padded = try preprocessWavBytes(allocator, four);
    defer allocator.free(padded);
    try std.testing.expectEqual(@as(f32, 0), padded[WINDOW_SAMPLES - 1]);
}

test "long input uses a deterministic center crop" {
    const allocator = std.testing.allocator;
    const count = WINDOW_SAMPLES + 4;
    const samples = try allocator.alloc(f64, count);
    defer allocator.free(samples);
    @memset(samples, 0);
    samples[1] = -0.75;
    samples[2] = 0.25;
    samples[count - 3] = 0.5;
    const wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32 }, samples);
    defer allocator.free(wav);
    const first = try preprocessWavBytes(allocator, wav);
    defer allocator.free(first);
    const second = try preprocessWavBytes(allocator, wav);
    defer allocator.free(second);
    try expectNear(0.25, first[0], 0.0001);
    try expectNear(0.5, first[WINDOW_SAMPLES - 1], 0.0001);
    try std.testing.expectEqualSlices(f32, first, second);
}

test "44.1 kHz windowed-sinc resampling preserves sine and impulse timing" {
    const allocator = std.testing.allocator;
    const rate: u32 = 44_100;
    const sine_frames: usize = 4410;
    const sine = try allocator.alloc(f64, sine_frames);
    defer allocator.free(sine);
    for (sine, 0..) |*sample, i| {
        sample.* = 0.7 * @sin(2.0 * std.math.pi * 1000.0 * @as(f64, @floatFromInt(i)) / rate);
    }
    const sine_wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32, .rate = rate }, sine);
    defer allocator.free(sine_wav);
    const sine_out = try preprocessWavBytes(allocator, sine_wav);
    defer allocator.free(sine_out);
    var squared: f64 = 0;
    for (sine_out[100..4900]) |sample| squared += @as(f64, sample) * sample;
    const rms = @sqrt(squared / 4800.0);
    try std.testing.expect(rms > 0.47 and rms < 0.52);
    try expectNear(0.7, sine_out[12], 0.03); // quarter-cycle at 48 kHz

    const impulse = try allocator.alloc(f64, 441);
    defer allocator.free(impulse);
    @memset(impulse, 0);
    impulse[100] = 1.0;
    const impulse_wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 64, .rate = rate }, impulse);
    defer allocator.free(impulse_wav);
    const impulse_out = try preprocessWavBytes(allocator, impulse_wav);
    defer allocator.free(impulse_out);
    var peak_index: usize = 0;
    var peak: f32 = 0;
    for (impulse_out[0..400], 0..) |sample, i| {
        if (@abs(sample) > peak) {
            peak = @abs(sample);
            peak_index = i;
        }
    }
    try std.testing.expect(peak_index >= 108 and peak_index <= 110);
    try std.testing.expect(peak > 0.85 and peak <= 1.0);
}

test "full streaming decode equals canonical PCM across rates, chunks and fractional tails" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const values = try allocator.alloc(f64, 8201 * 2);
    defer allocator.free(values);
    const pcm = try allocator.alloc(f32, values.len);
    defer allocator.free(pcm);
    var random = std.Random.DefaultPrng.init(871);
    for (values, pcm) |*value, *sample| {
        sample.* = random.random().float(f32) * 1.6 - 0.8;
        value.* = sample.*;
    }
    for ([_]u32{ 8000, 44100, 96000, 384000 }) |rate| {
        const wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32, .channels = 2, .rate = rate }, values);
        defer allocator.free(wav);
        try tmp.dir.writeFile(io, .{ .sub_path = "stream.wav", .data = wav });
        const path = try tmp.dir.realPathFileAlloc(io, "stream.wav", allocator);
        defer allocator.free(path);
        const expected = try canonicalizeInterleavedPcm(allocator, pcm, 8201, 2, rate);
        defer allocator.free(expected);
        for ([_]usize{ 17, 4096, 8192 }) |chunk| {
            var reader = try FingerprintReader.initFile(allocator, io, path);
            defer reader.deinit();
            var actual: std.ArrayList(f32) = .empty;
            defer actual.deinit(allocator);
            var buffer: [8192]f32 = undefined;
            while (true) {
                const count = try reader.next(buffer[0..chunk]);
                if (count == 0) break;
                try actual.appendSlice(allocator, buffer[0..count]);
            }
            try std.testing.expectEqualSlices(f32, expected, actual.items);
        }
        // The last source frame can lie outside the final sinc neighborhood.
        // Full-timeline validation must still reject it, including at 384 kHz.
        values[values.len - 1] = std.math.nan(f64);
        const corrupt = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32, .channels = 2, .rate = rate }, values);
        defer allocator.free(corrupt);
        try tmp.dir.writeFile(io, .{ .sub_path = "stream.wav", .data = corrupt });
        var reader = try FingerprintReader.initFile(allocator, io, path);
        defer reader.deinit();
        var buffer: [8192]f32 = undefined;
        var rejected = false;
        while (!rejected) {
            const count = reader.next(&buffer) catch |err| {
                try std.testing.expectEqual(error.NonFiniteSample, err);
                rejected = true;
                break;
            };
            try std.testing.expect(count != 0);
        }
        values[values.len - 1] = pcm[pcm.len - 1];
    }
}

test "host PCM stream matches file fingerprint samples and CLAP windows" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const Case = struct { rate: u32, frames: usize, push: usize, chunk: usize };
    const cases = [_]Case{
        .{ .rate = 8000, .frames = 26_417, .push = 777, .chunk = 8192 },
        .{ .rate = 16000, .frames = 40_001, .push = 4096, .chunk = 17 },
        .{ .rate = 44100, .frames = 1_000_003, .push = 32_768, .chunk = 8192 },
        .{ .rate = 48000, .frames = 501_001, .push = 9_999, .chunk = 4096 },
    };
    var random = std.Random.DefaultPrng.init(4211);
    for (cases) |case| {
        const pcm = try allocator.alloc(f32, case.frames * 2);
        defer allocator.free(pcm);
        const values = try allocator.alloc(f64, pcm.len);
        defer allocator.free(values);
        for (pcm, values) |*sample, *value| {
            sample.* = random.random().float(f32) * 1.6 - 0.8;
            value.* = sample.*;
        }
        const wav = try makeTestWav(allocator, .{ .encoding = .float, .bits = 32, .channels = 2, .rate = case.rate }, values);
        defer allocator.free(wav);
        try tmp.dir.writeFile(io, .{ .sub_path = "host.wav", .data = wav });
        const path = try tmp.dir.realPathFileAlloc(io, "host.wav", allocator);
        defer allocator.free(path);

        var expected: std.ArrayList(f32) = .empty;
        defer expected.deinit(allocator);
        var buffer: [FingerprintReader.max_chunk]f32 = undefined;
        {
            var reader = try FingerprintReader.initFile(allocator, io, path);
            defer reader.deinit();
            while (true) {
                const count = try reader.next(buffer[0..case.chunk]);
                if (count == 0) break;
                try expected.appendSlice(allocator, buffer[0..count]);
            }
        }

        var stream = try PcmStream.init(allocator, case.frames, 2, case.rate, true, true);
        defer stream.deinit();
        var actual: std.ArrayList(f32) = .empty;
        defer actual.deinit(allocator);
        var offset: usize = 0;
        while (offset < case.frames) {
            const count = @min(case.push, case.frames - offset);
            try stream.push(pcm[offset * 2 ..][0 .. count * 2]);
            offset += count;
            while (true) {
                const produced = try stream.nextFingerprint(buffer[0..case.chunk]);
                if (produced == 0) break;
                try actual.appendSlice(allocator, buffer[0..produced]);
            }
            // The fingerprint buffer holds one chunk's source, not the file.
            try std.testing.expect(stream.fingerprint.?.mono.items.len <= case.push + 2 * case.chunk * case.rate / FINGERPRINT_SAMPLE_RATE + 2 * FILTER_RADIUS + 4);
        }
        try std.testing.expect(stream.complete());
        try std.testing.expectEqualSlices(f32, expected.items, actual.items);
        try std.testing.expectError(error.HostAudioLengthMismatch, stream.push(pcm[0..2]));

        var file_windows = try WindowReader.initFile(allocator, io, path);
        defer file_windows.deinit();
        var host_windows = try stream.windowReader();
        const left = try allocator.alloc(f32, WINDOW_SAMPLES);
        defer allocator.free(left);
        const right = try allocator.alloc(f32, WINDOW_SAMPLES);
        defer allocator.free(right);
        var windows: usize = 0;
        while (try file_windows.next(left)) : (windows += 1) {
            try std.testing.expect(try host_windows.next(right));
            try std.testing.expectEqualSlices(f32, left, right);
        }
        try std.testing.expect(!try host_windows.next(right));
        try std.testing.expectEqual(audioWindowCount(try resampledFrameCount(case.frames, case.rate, SAMPLE_RATE)), windows);
    }
}

test "host PCM stream rejects invalid contracts before consuming frames" {
    const allocator = std.testing.allocator;
    try std.testing.expectError(error.InvalidPcmContract, PcmStream.init(allocator, 0, 1, 48000, true, true));
    try std.testing.expectError(error.FingerprintDurationLimit, PcmStream.init(allocator, 8000 * MAX_FINGERPRINT_SECONDS + 1, 1, 8000, true, false));
    try std.testing.expectError(error.EmptyAudio, PcmStream.init(allocator, 1, 1, 48000, true, false));
    var stream = try PcmStream.init(allocator, 4, 2, 48000, false, true);
    defer stream.deinit();
    try std.testing.expectError(error.InvalidPcmContract, stream.push(&.{ 0.1, 0.2, 0.3 }));
    try std.testing.expectError(error.NonFiniteSample, stream.push(&.{ 0.1, std.math.nan(f32) }));
    try std.testing.expectError(error.HostAudioLengthMismatch, stream.windowReader());
    try stream.push(&.{ 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8 });
    var windows = try stream.windowReader();
    const output = try allocator.alloc(f32, WINDOW_SAMPLES);
    defer allocator.free(output);
    try std.testing.expect(try windows.next(output));
    try std.testing.expect(!try windows.next(output));
}

test "resampler tables are shared per rate pair and owned once the shared set is full" {
    const allocator = std.testing.allocator;
    const first = try makePolyphaseTable(allocator, 44_100, SAMPLE_RATE);
    defer first.deinit(allocator);
    const again = try makePolyphaseTable(allocator, 44_100, SAMPLE_RATE);
    defer again.deinit(allocator);
    try std.testing.expect(first == .shared and again == .shared);
    try std.testing.expectEqual(first.shared, again.shared);
    // Distinct header rates eventually get owned tables that deinit frees.
    var rate: u32 = 1_000;
    const owned = while (rate < 1_000 + 2 * shared_tables.len) : (rate += 1) {
        const table = try makePolyphaseTable(allocator, rate, SAMPLE_RATE);
        if (table == .owned) break table;
        table.deinit(allocator);
    } else return error.TestUnexpectedResult;
    defer owned.deinit(allocator);
    try std.testing.expectEqual(POLYPHASE_TABLE_LEN, owned.weights().len);
}

test "rational resampler steps match direct positions" {
    for ([_][2]u32{ .{ 44_100, SAMPLE_RATE }, .{ 96_000, SAMPLE_RATE }, .{ 22_050, FINGERPRINT_SAMPLE_RATE }, .{ 192_000, FINGERPRINT_SAMPLE_RATE }, .{ 7, 3 } }) |rates| {
        var step = RationalStep.init(123_457, rates[0], rates[1]);
        for (123_457..133_457) |index| {
            const direct = RationalStep.init(index, rates[0], rates[1]);
            try std.testing.expectEqual(direct.base, step.base);
            try std.testing.expectEqual(direct.remainder, step.remainder);
            step.advance();
        }
    }
}
