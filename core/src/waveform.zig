const std = @import("std");
pub const types = @import("types.zig");

pub const ANALYZER_VERSION: u32 = 3;
pub const CODEC_VERSION: u32 = 3;
pub const PURPOSE_DETAILED: u32 = 1;
pub const PURPOSE_UNIVERSAL: u32 = 2;
pub const FLAG_LOUDNESS: u32 = 1;
pub const FLAG_CHANNEL_MASK: u32 = 1 << 1;
pub const FLAG_UNKNOWN_LAYOUT: u32 = 1 << 2;

pub const SPEAKER_FRONT_LEFT: u64 = 0x0001;
pub const SPEAKER_FRONT_RIGHT: u64 = 0x0002;
pub const SPEAKER_FRONT_CENTER: u64 = 0x0004;
pub const SPEAKER_LOW_FREQUENCY: u64 = 0x0008;
pub const SPEAKER_BACK_LEFT: u64 = 0x0010;
pub const SPEAKER_BACK_RIGHT: u64 = 0x0020;
pub const SPEAKER_SIDE_LEFT: u64 = 0x0200;
pub const SPEAKER_SIDE_RIGHT: u64 = 0x0400;
const SPEAKER_SURROUND_MASK: u64 = SPEAKER_BACK_LEFT | SPEAKER_BACK_RIGHT | SPEAKER_SIDE_LEFT | SPEAKER_SIDE_RIGHT;
pub const BACKEND_AUTO: u32 = 0;
pub const BACKEND_PORTABLE: u32 = 1;
pub const BACKEND_ACCELERATE: u32 = 2;
pub const LAYOUT_PLANAR: u32 = 1;
pub const LAYOUT_INTERLEAVED: u32 = 2;
pub const TIER_UNIVERSAL: u32 = 1;
pub const TIER_DETAILED: u32 = 2;
pub const RESULT_LOUDNESS_COMPLETE: u32 = 1;
pub const RESULT_LUFS_VALID: u32 = 2;
pub const RESULT_SAMPLE_PEAK_VALID: u32 = 4;
pub const RESULT_UNIVERSAL_AVAILABLE: u32 = 8;
pub const RESULT_DETAILED_AVAILABLE: u32 = 16;
pub const MAX_CHANNELS: u32 = 256;
pub const MAX_PUSH_FRAMES: u64 = 32_768;
pub const MAX_LEVELS: usize = 4;
pub const MIN_LOUDNESS_SAMPLE_RATE: f64 = 8_000;
const MAX_BUCKETS: usize = 4096;
const UNIVERSAL_BUCKETS: usize = 512;
const HISTOGRAM_BINS: usize = 120_001;
const WVT3_MAGIC: u32 = 0x3354_5657;
const WVT3_FORMAT_VERSION: u32 = 1;
const WVT3_HEADER_BYTES: usize = 88;
const WVT3_CHECKSUM_BYTES: usize = 8;
const MAX_WVT3_BYTES: usize = 4 * 1024 * 1024;

pub const Error = error{
    InvalidArgument,
    UnsupportedVersion,
    InvalidState,
    UnsupportedBackend,
    OutOfMemory,
    Cancelled,
    FrameCountMismatch,
    BufferTooSmall,
    CorruptWvt3,
};

const State = enum { accepting, finished, failed };

const Biquad = struct {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
    z1: f64 = 0,
    z2: f64 = 0,

    fn process(self: *Biquad, input: f64) f64 {
        const output = self.b0 * input + self.z1;
        self.z1 = self.b1 * input - self.a1 * output + self.z2;
        self.z2 = self.b2 * input - self.a2 * output;
        return output;
    }

    fn shelf(sample_rate: f64) Biquad {
        const frequency = 1681.974450955533;
        const gain: f64 = 3.999843853973347;
        const q = 0.7071752369554196;
        const k = @tan(std.math.pi * frequency / sample_rate);
        const vh = std.math.pow(f64, 10, gain / 20);
        const vb = std.math.pow(f64, vh, 0.4996667741545416);
        const a0 = 1 + k / q + k * k;
        return .{
            .b0 = (vh + vb * k / q + k * k) / a0,
            .b1 = 2 * (k * k - vh) / a0,
            .b2 = (vh - vb * k / q + k * k) / a0,
            .a1 = 2 * (k * k - 1) / a0,
            .a2 = (1 - k / q + k * k) / a0,
        };
    }

    fn highPass(sample_rate: f64) Biquad {
        const frequency = 38.13547087602444;
        const q = 0.5003270373238773;
        const k = @tan(std.math.pi * frequency / sample_rate);
        const a0 = 1 + k / q + k * k;
        return .{
            .b0 = 1,
            .b1 = -2,
            .b2 = 1,
            .a1 = 2 * (k * k - 1) / a0,
            .a2 = (1 - k / q + k * k) / a0,
        };
    }
};

const KFilter = struct {
    shelf_filter: Biquad,
    high_pass: Biquad,

    fn init(sample_rate: f64) KFilter {
        return .{ .shelf_filter = Biquad.shelf(sample_rate), .high_pass = Biquad.highPass(sample_rate) };
    }

    fn process(self: *KFilter, sample: f64) f64 {
        return self.high_pass.process(self.shelf_filter.process(sample));
    }
};

/// Two K-weighting filters advanced in vector lanes; each lane performs
/// exactly the scalar `Biquad.process` arithmetic.
const KFilterPair = struct {
    const V = @Vector(2, f64);
    shelf: [5]V,
    shelf_state: [2]V,
    high: [5]V,
    high_state: [2]V,

    fn load(filters: *const [2]KFilter) KFilterPair {
        return .{
            .shelf = coefficients(filters[0].shelf_filter, filters[1].shelf_filter),
            .shelf_state = .{ .{ filters[0].shelf_filter.z1, filters[1].shelf_filter.z1 }, .{ filters[0].shelf_filter.z2, filters[1].shelf_filter.z2 } },
            .high = coefficients(filters[0].high_pass, filters[1].high_pass),
            .high_state = .{ .{ filters[0].high_pass.z1, filters[1].high_pass.z1 }, .{ filters[0].high_pass.z2, filters[1].high_pass.z2 } },
        };
    }

    fn store(self: KFilterPair, filters: *[2]KFilter) void {
        inline for (filters, 0..) |*filter, lane| {
            filter.shelf_filter.z1 = self.shelf_state[0][lane];
            filter.shelf_filter.z2 = self.shelf_state[1][lane];
            filter.high_pass.z1 = self.high_state[0][lane];
            filter.high_pass.z2 = self.high_state[1][lane];
        }
    }

    fn coefficients(a: Biquad, b: Biquad) [5]V {
        return .{ .{ a.b0, b.b0 }, .{ a.b1, b.b1 }, .{ a.b2, b.b2 }, .{ a.a1, b.a1 }, .{ a.a2, b.a2 } };
    }

    fn section(c: [5]V, state: *[2]V, input: V) V {
        const output = c[0] * input + state[0];
        state[0] = c[1] * input - c[3] * output + state[1];
        state[1] = c[2] * input - c[4] * output;
        return output;
    }

    fn process(self: *KFilterPair, input: [2]f32) V {
        const x: V = .{ input[0], input[1] };
        return section(self.high, &self.high_state, section(self.shelf, &self.shelf_state, x));
    }
};

fn sumSquares(values: []const f64) f64 {
    const V = @Vector(4, f64);
    var lanes: V = @splat(0);
    var index: usize = 0;
    while (index + 4 <= values.len) : (index += 4) {
        const value: V = values[index..][0..4].*;
        lanes += value * value;
    }
    var total = @reduce(.Add, lanes);
    for (values[index..]) |value| total += value * value;
    return total;
}

const Loudness = struct {
    allocator: std.mem.Allocator,
    filters: []KFilter,
    weights: []f64,
    power_sums: []f64,
    counts: []u64,
    segment_frames: u64,
    segment_energy: f64 = 0,
    frames_in_segment: u64 = 0,
    recent_energy: [4]f64 = @splat(0),
    recent_frames: [4]u64 = @splat(0),
    recent_count: usize = 0,
    absolute_power_sum: f64 = 0,
    absolute_block_count: u64 = 0,
    min_bin: usize = HISTOGRAM_BINS,
    max_bin: usize = 0,
    total_energy: f64 = 0,
    total_frames: u64 = 0,

    fn init(allocator: std.mem.Allocator, sample_rate: f64, channel_count: usize, total_frames: u64, flags: u32, channel_mask: u64) !Loudness {
        const filters = try allocator.alloc(KFilter, channel_count);
        errdefer allocator.free(filters);
        const weights = try allocator.alloc(f64, channel_count);
        errdefer allocator.free(weights);
        if ((flags & FLAG_CHANNEL_MASK) != 0) {
            var remaining = channel_mask;
            for (filters, 0..) |*filter, channel| {
                filter.* = KFilter.init(sample_rate);
                const bit = remaining & (~remaining +% 1);
                remaining &= remaining - 1;
                weights[channel] = if (bit == SPEAKER_LOW_FREQUENCY)
                    0
                else if ((bit & SPEAKER_SURROUND_MASK) != 0)
                    1.41
                else
                    1;
            }
        } else if ((flags & FLAG_UNKNOWN_LAYOUT) != 0) {
            for (filters, 0..) |*filter, channel| {
                filter.* = KFilter.init(sample_rate);
                weights[channel] = 1;
            }
        } else {
            // Legacy positional fallback for callers that do not pass a layout flag.
            for (filters, 0..) |*filter, channel| {
                filter.* = KFilter.init(sample_rate);
                weights[channel] = if (channel_count >= 6 and channel == 3)
                    0
                else if (channel_count >= 6 and channel >= 4)
                    1.41
                else
                    1;
            }
        }
        const segment_frames = @max(1, @as(u64, @intFromFloat(@round(sample_rate * 0.1))));
        // A gating block needs four full 100 ms segments, so shorter one-shots
        // never touch the histogram. Bins are zeroed lazily as the touched
        // range grows instead of clearing all 1.9 MB per file.
        const bins: usize = if (total_frames < segment_frames * 4) 0 else HISTOGRAM_BINS;
        const power_sums = try allocator.alloc(f64, bins);
        errdefer allocator.free(power_sums);
        const counts = try allocator.alloc(u64, bins);
        errdefer allocator.free(counts);
        return .{
            .allocator = allocator,
            .filters = filters,
            .weights = weights,
            .power_sums = power_sums,
            .counts = counts,
            .segment_frames = segment_frames,
        };
    }

    fn deinit(self: *Loudness) void {
        self.allocator.free(self.filters);
        self.allocator.free(self.weights);
        self.allocator.free(self.power_sums);
        self.allocator.free(self.counts);
    }

    /// Filters a block of sanitized channel planes into `filtered`
    /// (channel-major), then adds each channel's sum of squares per 100 ms
    /// segment run, the order the Accelerate analyzer used.
    fn consumeBlock(self: *Loudness, planes: []const []const f32, frames: usize, filtered: []f64) void {
        // Channel pairs share vector lanes: the same per-lane arithmetic as
        // scalar filtering, with two independent recurrences in flight.
        var channel: usize = 0;
        while (channel + 2 <= planes.len) : (channel += 2) {
            var pair = KFilterPair.load(self.filters[channel..][0..2]);
            const left = planes[channel][0..frames];
            const right = planes[channel + 1][0..frames];
            const left_out = filtered[channel * frames ..][0..frames];
            const right_out = filtered[(channel + 1) * frames ..][0..frames];
            for (left, right, left_out, right_out) |l, r, *lo, *ro| {
                const output = pair.process(.{ l, r });
                lo.* = output[0];
                ro.* = output[1];
            }
            pair.store(self.filters[channel..][0..2]);
        }
        if (channel < planes.len) {
            var local = self.filters[channel];
            for (filtered[channel * frames ..][0..frames], planes[channel][0..frames]) |*output, raw| output.* = local.process(@floatCast(raw));
            self.filters[channel] = local;
        }
        var start: usize = 0;
        while (start < frames) {
            const run: usize = @intCast(@min(self.segment_frames - self.frames_in_segment, frames - start));
            for (self.weights, 0..) |weight, index| {
                if (weight == 0) continue;
                self.segment_energy += sumSquares(filtered[index * frames + start ..][0..run]) * weight;
            }
            start += run;
            self.frames_in_segment += run;
            if (self.frames_in_segment == self.segment_frames) self.appendSegment();
        }
    }

    fn finishStream(self: *Loudness) void {
        if (self.frames_in_segment > 0) self.appendSegment();
    }

    fn appendSegment(self: *Loudness) void {
        const frames = @max(self.frames_in_segment, 1);
        self.total_energy += self.segment_energy;
        self.total_frames += frames;
        if (self.recent_count < 4) {
            self.recent_energy[self.recent_count] = self.segment_energy;
            self.recent_frames[self.recent_count] = frames;
            self.recent_count += 1;
        }
        if (self.recent_count == 4) {
            var frame_count: u64 = 0;
            var energy: f64 = 0;
            for (0..4) |index| {
                frame_count += self.recent_frames[index];
                energy += self.recent_energy[index];
            }
            if (frame_count == self.segment_frames * 4) self.appendBlockPower(energy / @as(f64, @floatFromInt(frame_count)));
            for (0..3) |index| {
                self.recent_energy[index] = self.recent_energy[index + 1];
                self.recent_frames[index] = self.recent_frames[index + 1];
            }
            self.recent_count = 3;
        }
        self.segment_energy = 0;
        self.frames_in_segment = 0;
    }

    fn appendBlockPower(self: *Loudness, power: f64) void {
        if (!(power > 0) or !std.math.isFinite(power)) return;
        const loudness = -0.691 + 10 * @log10(power);
        if (!(loudness > -70)) return;
        self.absolute_power_sum += power;
        self.absolute_block_count += 1;
        const raw_index: i64 = @intFromFloat(@floor((loudness + 70) * 1000));
        const index: usize = @intCast(std.math.clamp(raw_index, 0, HISTOGRAM_BINS - 1));
        if (self.counts.len == 0) return; // Defensive: init sized for no blocks.
        if (self.min_bin > self.max_bin) {
            self.min_bin = index;
            self.max_bin = index;
            self.power_sums[index] = 0;
            self.counts[index] = 0;
        } else if (index < self.min_bin) {
            @memset(self.power_sums[index..self.min_bin], 0);
            @memset(self.counts[index..self.min_bin], 0);
            self.min_bin = index;
        } else if (index > self.max_bin) {
            @memset(self.power_sums[self.max_bin + 1 .. index + 1], 0);
            @memset(self.counts[self.max_bin + 1 .. index + 1], 0);
            self.max_bin = index;
        }
        self.power_sums[index] += power;
        self.counts[index] += 1;
    }

    fn integrated(self: *const Loudness) ?f64 {
        if (self.absolute_block_count == 0) {
            if (self.total_frames == 0 or !(self.total_energy > 0) or !std.math.isFinite(self.total_energy)) return null;
            const power = self.total_energy / @as(f64, @floatFromInt(self.total_frames));
            const value = -0.691 + 10 * @log10(power);
            return if (std.math.isFinite(value) and value > -70) value else null;
        }
        const preliminary = self.absolute_power_sum / @as(f64, @floatFromInt(self.absolute_block_count));
        if (!(preliminary > 0) or !std.math.isFinite(preliminary)) return null;
        const threshold = -0.691 + 10 * @log10(preliminary) - 10;
        var power_sum: f64 = 0;
        var count: u64 = 0;
        if (self.min_bin <= self.max_bin) {
            for (self.min_bin..self.max_bin + 1) |index| {
                const bin_count = self.counts[index];
                if (bin_count == 0) continue;
                const center = -70 + (@as(f64, @floatFromInt(index)) + 0.5) / 1000;
                if (center > threshold) {
                    power_sum += self.power_sums[index];
                    count += bin_count;
                }
            }
        }
        if (count == 0 or !(power_sum > 0) or !std.math.isFinite(power_sum)) return null;
        const result = -0.691 + 10 * @log10(power_sum / @as(f64, @floatFromInt(count)));
        return if (std.math.isFinite(result)) result else null;
    }
};

pub const Level = struct {
    bucket_count: usize,
    rendered_channels: usize,
    codes: []i8,
};

pub const Result = struct {
    allocator: std.mem.Allocator,
    purpose: u32,
    resolved_backend: u32 = BACKEND_PORTABLE,
    flags: u32,
    sample_rate: f64,
    frame_count: u64,
    source_channel_count: u32,
    rendered_channel_count: u32,
    source_file_size: i64,
    source_mtime_ns: i64,
    source_content_hash: i64,
    integrated_lufs: ?f64,
    sample_peak_dbfs: ?f64,
    levels: []Level,

    pub fn deinit(self: *Result) void {
        for (self.levels) |level| self.allocator.free(level.codes);
        self.allocator.free(self.levels);
        self.allocator.destroy(self);
    }

    pub fn fillInfo(self: *const Result, info: *types.WSWaveformResultInfo) void {
        info.* = std.mem.zeroes(types.WSWaveformResultInfo);
        info.struct_size = @sizeOf(types.WSWaveformResultInfo);
        info.version = types.WS_WAVEFORM_RESULT_INFO_VERSION;
        info.analyzer_version = ANALYZER_VERSION;
        info.codec_version = CODEC_VERSION;
        info.purpose = self.purpose;
        info.resolved_backend = self.resolved_backend;
        info.flags = self.flags;
        info.level_count = @intCast(self.levels.len);
        info.sample_rate = self.sample_rate;
        info.frame_count = self.frame_count;
        info.source_channel_count = self.source_channel_count;
        info.rendered_channel_count = self.rendered_channel_count;
        for (self.levels, 0..) |level, index| info.level_bucket_counts[index] = @intCast(level.bucket_count);
        info.source_file_size = self.source_file_size;
        info.source_mtime_ns = self.source_mtime_ns;
        info.source_content_hash = self.source_content_hash;
        info.integrated_lufs = self.integrated_lufs orelse std.math.nan(f64);
        info.sample_peak_dbfs = self.sample_peak_dbfs orelse std.math.nan(f64);
    }
};

pub const Analyzer = struct {
    allocator: std.mem.Allocator,
    config: types.WSWaveformAnalyzerConfig,
    state: State = .accepting,
    cancelled: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    rendered_channels: usize,
    base_bucket_count: usize,
    minima: []f32,
    maxima: []f32,
    touched: []bool,
    loudness: ?Loudness,
    sample_peak: f32 = 0,
    frames_seen: u64 = 0,
    /// Sanitized channel-major samples and loudness filter output for one block.
    block_samples: []f32,
    block_filtered: []f64,
    block_planes: [][]const f32,

    const BLOCK_FRAMES: usize = 1024;

    pub fn create(allocator: std.mem.Allocator, config: types.WSWaveformAnalyzerConfig) !*Analyzer {
        try validateConfig(config);
        const analyzer = try allocator.create(Analyzer);
        errdefer allocator.destroy(analyzer);
        const rendered_channels: usize = @min(config.channel_count, 2);
        const base_count: usize = if (config.purpose == PURPOSE_UNIVERSAL and config.total_frames >= MAX_BUCKETS)
            UNIVERSAL_BUCKETS
        else
            @min(@as(usize, @intCast(config.total_frames)), MAX_BUCKETS);
        const extrema_count = std.math.mul(usize, base_count, rendered_channels) catch return error.InvalidArgument;
        const minima = try allocator.alloc(f32, extrema_count);
        errdefer allocator.free(minima);
        @memset(minima, std.math.inf(f32));
        const maxima = try allocator.alloc(f32, extrema_count);
        errdefer allocator.free(maxima);
        @memset(maxima, -std.math.inf(f32));
        const touched = try allocator.alloc(bool, base_count);
        errdefer allocator.free(touched);
        @memset(touched, false);
        const block_samples = try allocator.alloc(f32, BLOCK_FRAMES * config.channel_count);
        errdefer allocator.free(block_samples);
        const block_filtered = try allocator.alloc(f64, if ((config.flags & FLAG_LOUDNESS) != 0) BLOCK_FRAMES * config.channel_count else 0);
        errdefer allocator.free(block_filtered);
        const block_planes = try allocator.alloc([]const f32, config.channel_count);
        errdefer allocator.free(block_planes);
        var loudness: ?Loudness = null;
        if ((config.flags & FLAG_LOUDNESS) != 0) loudness = try Loudness.init(allocator, config.sample_rate, config.channel_count, config.total_frames, config.flags, config.reserved[0]);
        analyzer.* = .{
            .allocator = allocator,
            .config = config,
            .rendered_channels = rendered_channels,
            .base_bucket_count = base_count,
            .minima = minima,
            .maxima = maxima,
            .touched = touched,
            .loudness = loudness,
            .block_samples = block_samples,
            .block_filtered = block_filtered,
            .block_planes = block_planes,
        };
        return analyzer;
    }

    pub fn deinit(self: *Analyzer) void {
        if (self.loudness) |*loudness| loudness.deinit();
        self.allocator.free(self.minima);
        self.allocator.free(self.maxima);
        self.allocator.free(self.touched);
        self.allocator.free(self.block_samples);
        self.allocator.free(self.block_filtered);
        self.allocator.free(self.block_planes);
        self.allocator.destroy(self);
    }

    pub fn cancel(self: *Analyzer) void {
        self.cancelled.store(true, .release);
    }

    pub fn push(self: *Analyzer, buffer: types.WSWaveformPCMBuffer) !void {
        if (self.state != .accepting) return error.InvalidState;
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        try validateBuffer(self, buffer);
        if (buffer.frame_count > self.config.total_frames - self.frames_seen) return error.FrameCountMismatch;
        const frames: usize = @intCast(buffer.frame_count);
        const channels: usize = self.config.channel_count;
        var block_start: usize = 0;
        while (block_start < frames) : (block_start += BLOCK_FRAMES) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            const count = @min(BLOCK_FRAMES, frames - block_start);
            // Envelope-only analysis needs neither the peak nor unrendered
            // channels, which only feed loudness.
            const used = if (self.loudness == null) self.rendered_channels else channels;
            // Sanitize into channel-major planes so later passes are branch-free.
            for (0..used) |channel| {
                const plane = self.block_samples[channel * count ..][0..count];
                if (buffer.layout == LAYOUT_PLANAR) {
                    sanitize(plane, buffer.planes.?[channel].?[block_start..][0..count]);
                } else for (plane, block_start..) |*sample, frame| {
                    const raw = buffer.interleaved.?[frame * channels + channel];
                    sample.* = if (std.math.isFinite(raw)) raw else 0;
                }
                self.block_planes[channel] = plane;
            }
            const first = self.frames_seen + block_start;
            self.accumulateExtrema(first, count);
            if (self.loudness == null) continue;
            for (self.block_planes[0..channels]) |plane| self.sample_peak = @max(self.sample_peak, peakMagnitude(plane));
            self.loudness.?.consumeBlock(self.block_planes[0..channels], count, self.block_filtered[0 .. count * channels]);
        }
        self.frames_seen += buffer.frame_count;
    }

    /// Reduces the sanitized block into its buckets, one contiguous frame
    /// range per bucket instead of one division per frame.
    fn accumulateExtrema(self: *Analyzer, first: u64, count: usize) void {
        const total = self.config.total_frames;
        const buckets: u64 = self.base_bucket_count;
        var offset: usize = 0;
        while (offset < count) {
            const absolute = first + offset;
            const bucket: usize = @intCast((@as(u128, absolute) * buckets) / total);
            // First frame of the next bucket: ceil((bucket + 1) * total / buckets).
            const next_start: u64 = @intCast((@as(u128, bucket + 1) * total + buckets - 1) / buckets);
            const end: usize = @intCast(@min(@as(u64, count), next_start - first));
            self.touched[bucket] = true;
            for (self.block_planes[0..self.rendered_channels], 0..) |plane, channel| {
                const range = minMax(plane[offset..end]);
                const index = channel * self.base_bucket_count + bucket;
                self.minima[index] = @min(self.minima[index], range[0]);
                self.maxima[index] = @max(self.maxima[index], range[1]);
            }
            offset = end;
        }
    }

    pub fn finish(self: *Analyzer) !*Result {
        if (self.state != .accepting) return error.InvalidState;
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        if (self.frames_seen != self.config.total_frames) return error.FrameCountMismatch;
        if (self.loudness) |*loudness| loudness.finishStream();
        for (self.touched, 0..) |was_touched, bucket| {
            if (was_touched) continue;
            for (0..self.rendered_channels) |channel| {
                const index = channel * self.base_bucket_count + bucket;
                self.minima[index] = 0;
                self.maxima[index] = 0;
            }
        }
        const result = try resultFromFloatBase(
            self.allocator,
            self.config.purpose,
            BACKEND_PORTABLE,
            self.config.sample_rate,
            self.config.total_frames,
            self.config.channel_count,
            @intCast(self.rendered_channels),
            self.config.source_file_size,
            self.config.source_mtime_ns,
            self.config.source_content_hash,
            self.loudness != null,
            if (self.loudness) |*loudness| loudness.integrated() else null,
            if (self.loudness != null and self.sample_peak > 0) 20 * @log10(@as(f64, self.sample_peak)) else null,
            self.minima,
            self.maxima,
            self.base_bucket_count,
        );
        self.state = .finished;
        return result;
    }
};

fn validateConfig(config: types.WSWaveformAnalyzerConfig) !void {
    if (config.struct_size != @sizeOf(types.WSWaveformAnalyzerConfig) or config.version != types.WS_WAVEFORM_ANALYZER_ABI_VERSION) return error.UnsupportedVersion;
    if (config.purpose != PURPOSE_DETAILED and config.purpose != PURPOSE_UNIVERSAL) return error.InvalidArgument;
    const allowed_flags = FLAG_LOUDNESS | FLAG_CHANNEL_MASK | FLAG_UNKNOWN_LAYOUT;
    const has_mask = (config.flags & FLAG_CHANNEL_MASK) != 0;
    const has_unknown = (config.flags & FLAG_UNKNOWN_LAYOUT) != 0;
    if ((config.flags & ~allowed_flags) != 0 or (has_mask and has_unknown) or config.reserved0 != 0 or config.reserved1 != 0 or config.reserved[1] != 0) return error.InvalidArgument;
    if (has_mask) {
        if (config.reserved[0] == 0 or @popCount(config.reserved[0]) != config.channel_count) return error.InvalidArgument;
    } else if (config.reserved[0] != 0) return error.InvalidArgument;
    if (config.backend == BACKEND_ACCELERATE) return error.UnsupportedBackend;
    if (config.backend != BACKEND_AUTO and config.backend != BACKEND_PORTABLE) return error.UnsupportedBackend;
    if (!std.math.isFinite(config.sample_rate) or config.sample_rate < 1 or config.sample_rate > 768_000) return error.InvalidArgument;
    if ((config.flags & FLAG_LOUDNESS) != 0 and config.sample_rate < MIN_LOUDNESS_SAMPLE_RATE) return error.InvalidArgument;
    if (config.total_frames == 0 or config.total_frames > std.math.maxInt(i64)) return error.InvalidArgument;
    if (config.channel_count == 0 or config.channel_count > MAX_CHANNELS) return error.InvalidArgument;
    if (config.source_file_size < 0 or config.source_mtime_ns < 0) return error.InvalidArgument;
}

fn validateBuffer(analyzer: *const Analyzer, buffer: types.WSWaveformPCMBuffer) !void {
    if (buffer.struct_size != @sizeOf(types.WSWaveformPCMBuffer) or buffer.version != types.WS_WAVEFORM_PCM_BUFFER_VERSION) return error.UnsupportedVersion;
    if (buffer.reserved[0] != 0 or buffer.reserved[1] != 0 or buffer.channel_count != analyzer.config.channel_count or buffer.frame_count == 0 or buffer.frame_count > MAX_PUSH_FRAMES) return error.InvalidArgument;
    if (buffer.layout == LAYOUT_PLANAR) {
        if (buffer.planes == null or buffer.interleaved != null) return error.InvalidArgument;
        const planes = buffer.planes.?;
        for (0..buffer.channel_count) |channel| if (planes[channel] == null) return error.InvalidArgument;
    } else if (buffer.layout == LAYOUT_INTERLEAVED) {
        if (buffer.interleaved == null or buffer.planes != null) return error.InvalidArgument;
    } else return error.InvalidArgument;
}

const Lane = @Vector(8, f32);

/// Copies `source`, replacing NaN and infinities with zero.
fn sanitize(destination: []f32, source: []const f32) void {
    const infinity: Lane = @splat(std.math.inf(f32));
    const zero: Lane = @splat(0);
    var index: usize = 0;
    while (index + 8 <= source.len) : (index += 8) {
        const lane: Lane = source[index..][0..8].*;
        destination[index..][0..8].* = @select(f32, @abs(lane) < infinity, lane, zero);
    }
    for (destination[index..source.len], source[index..]) |*sample, raw| sample.* = if (std.math.isFinite(raw)) raw else 0;
}

fn peakMagnitude(samples: []const f32) f32 {
    var peak: Lane = @splat(0);
    var index: usize = 0;
    while (index + 8 <= samples.len) : (index += 8) {
        const lane: Lane = samples[index..][0..8].*;
        peak = @max(peak, @abs(lane));
    }
    var result = @reduce(.Max, peak);
    for (samples[index..]) |sample| result = @max(result, @abs(sample));
    return result;
}

/// Minimum and maximum of finite samples; empty input yields (+inf, -inf).
fn minMax(samples: []const f32) [2]f32 {
    var low: Lane = @splat(std.math.inf(f32));
    var high: Lane = @splat(-std.math.inf(f32));
    var index: usize = 0;
    while (index + 8 <= samples.len) : (index += 8) {
        const lane: Lane = samples[index..][0..8].*;
        low = @min(low, lane);
        high = @max(high, lane);
    }
    var result = [2]f32{ @reduce(.Min, low), @reduce(.Max, high) };
    for (samples[index..]) |sample| {
        result[0] = @min(result[0], sample);
        result[1] = @max(result[1], sample);
    }
    return result;
}

fn muEncode(raw: f32) i8 {
    const value = if (std.math.isFinite(raw)) std.math.clamp(raw, -1, 1) else 0;
    if (value == 0) return 0;
    const mu: f32 = 255;
    const magnitude = std.math.log1p(mu * @abs(value)) / std.math.log1p(mu);
    const rounded: i32 = @intFromFloat(@floor(magnitude * 127 + 0.5));
    const code: i8 = @intCast(std.math.clamp(rounded, 0, 127));
    return if (value < 0) -code else code;
}

pub fn muDecode(code: i8) !f32 {
    if (code == std.math.minInt(i8)) return error.CorruptWvt3;
    if (code == 0) return 0;
    const mu: f32 = 255;
    const magnitude = std.math.expm1(@as(f32, @floatFromInt(@abs(@as(i16, code)))) / 127 * std.math.log1p(mu)) / mu;
    return if (code < 0) -magnitude else magnitude;
}

fn allocLevelFromFloat(allocator: std.mem.Allocator, minima: []const f32, maxima: []const f32, channels: usize, buckets: usize) !Level {
    const codes = try allocator.alloc(i8, channels * buckets * 2);
    for (0..channels) |channel| for (0..buckets) |bucket| {
        const source = channel * buckets + bucket;
        const target = (channel * buckets + bucket) * 2;
        codes[target] = muEncode(minima[source]);
        codes[target + 1] = muEncode(maxima[source]);
    };
    return .{ .bucket_count = buckets, .rendered_channels = channels, .codes = codes };
}

fn reduceLevel(allocator: std.mem.Allocator, source: Level, target_buckets: usize) !Level {
    const codes = try allocator.alloc(i8, source.rendered_channels * target_buckets * 2);
    for (0..source.rendered_channels) |channel| for (0..target_buckets) |bucket| {
        const start = bucket * source.bucket_count / target_buckets;
        const end = @max(start + 1, (bucket + 1) * source.bucket_count / target_buckets);
        var low: i8 = 127;
        var high: i8 = -127;
        for (start..@min(end, source.bucket_count)) |index| {
            const offset = (channel * source.bucket_count + index) * 2;
            low = @min(low, source.codes[offset]);
            high = @max(high, source.codes[offset + 1]);
        }
        const target = (channel * target_buckets + bucket) * 2;
        codes[target] = low;
        codes[target + 1] = high;
    };
    return .{ .bucket_count = target_buckets, .rendered_channels = source.rendered_channels, .codes = codes };
}

fn buildDetailedLevels(allocator: std.mem.Allocator, base: Level) ![]Level {
    var counts: [MAX_LEVELS]usize = undefined;
    var count_len: usize = 0;
    var count: usize = @min(UNIVERSAL_BUCKETS, base.bucket_count);
    while (count < base.bucket_count) {
        if (count_len >= MAX_LEVELS - 1 or count == 0) return error.InvalidArgument;
        counts[count_len] = count;
        count_len += 1;
        count = @min(base.bucket_count, std.math.mul(usize, count, 2) catch base.bucket_count);
    }
    counts[count_len] = base.bucket_count;
    count_len += 1;
    const levels = try allocator.alloc(Level, count_len);
    errdefer allocator.free(levels);
    var initialized: usize = 0;
    errdefer for (levels[0..initialized]) |level| allocator.free(level.codes);
    for (counts[0..count_len], 0..) |target, index| {
        levels[index] = if (target == base.bucket_count)
            .{ .bucket_count = base.bucket_count, .rendered_channels = base.rendered_channels, .codes = try allocator.dupe(i8, base.codes) }
        else
            try reduceLevel(allocator, base, target);
        initialized += 1;
    }
    return levels;
}

fn resultFromFloatBase(
    allocator: std.mem.Allocator,
    purpose: u32,
    backend: u32,
    sample_rate: f64,
    frame_count: u64,
    source_channels: u32,
    rendered_channels: u32,
    source_file_size: i64,
    source_mtime_ns: i64,
    source_content_hash: i64,
    loudness_complete: bool,
    integrated_lufs: ?f64,
    sample_peak_dbfs: ?f64,
    minima: []const f32,
    maxima: []const f32,
    base_bucket_count: usize,
) !*Result {
    const base = try allocLevelFromFloat(allocator, minima, maxima, rendered_channels, base_bucket_count);
    defer allocator.free(base.codes);
    const levels = if (purpose == PURPOSE_DETAILED)
        try buildDetailedLevels(allocator, base)
    else blk: {
        const target = @min(UNIVERSAL_BUCKETS, base.bucket_count);
        const output = try allocator.alloc(Level, 1);
        errdefer allocator.free(output);
        output[0] = if (target == base.bucket_count)
            .{ .bucket_count = base.bucket_count, .rendered_channels = base.rendered_channels, .codes = try allocator.dupe(i8, base.codes) }
        else
            try reduceLevel(allocator, base, target);
        break :blk output;
    };
    errdefer {
        for (levels) |level| allocator.free(level.codes);
        allocator.free(levels);
    }
    const result = try allocator.create(Result);
    var flags: u32 = RESULT_UNIVERSAL_AVAILABLE;
    if (purpose == PURPOSE_DETAILED) flags |= RESULT_DETAILED_AVAILABLE;
    if (loudness_complete) flags |= RESULT_LOUDNESS_COMPLETE;
    if (integrated_lufs != null) flags |= RESULT_LUFS_VALID;
    if (sample_peak_dbfs != null) flags |= RESULT_SAMPLE_PEAK_VALID;
    result.* = .{
        .allocator = allocator,
        .purpose = purpose,
        .resolved_backend = backend,
        .flags = flags,
        .sample_rate = sample_rate,
        .frame_count = frame_count,
        .source_channel_count = source_channels,
        .rendered_channel_count = rendered_channels,
        .source_file_size = source_file_size,
        .source_mtime_ns = source_mtime_ns,
        .source_content_hash = source_content_hash,
        .integrated_lufs = integrated_lufs,
        .sample_peak_dbfs = sample_peak_dbfs,
        .levels = levels,
    };
    return result;
}

pub fn resultFromHost(allocator: std.mem.Allocator, info: types.WSWaveformResultInfo, peaks: []const types.WSWaveformPeak) !*Result {
    if (info.struct_size != @sizeOf(types.WSWaveformResultInfo) or info.version != types.WS_WAVEFORM_RESULT_INFO_VERSION) return error.UnsupportedVersion;
    if (info.purpose != PURPOSE_DETAILED and info.purpose != PURPOSE_UNIVERSAL) return error.InvalidArgument;
    if (!std.math.isFinite(info.sample_rate) or info.sample_rate < 1 or info.sample_rate > 768_000 or info.frame_count == 0 or info.frame_count > std.math.maxInt(i64) or info.source_channel_count == 0 or info.source_channel_count > MAX_CHANNELS or info.rendered_channel_count == 0 or info.rendered_channel_count > 2 or info.rendered_channel_count > info.source_channel_count or info.level_count == 0 or info.level_count > MAX_LEVELS or info.source_file_size < 0 or info.source_mtime_ns < 0) return error.InvalidArgument;
    if ((info.flags & RESULT_LOUDNESS_COMPLETE) != 0 and info.sample_rate < MIN_LOUDNESS_SAMPLE_RATE) return error.InvalidArgument;
    const bucket_count: usize = info.level_bucket_counts[info.level_count - 1];
    if (bucket_count == 0 or bucket_count > MAX_BUCKETS or peaks.len != bucket_count * info.rendered_channel_count) return error.InvalidArgument;
    const minima = try allocator.alloc(f32, peaks.len);
    defer allocator.free(minima);
    const maxima = try allocator.alloc(f32, peaks.len);
    defer allocator.free(maxima);
    for (peaks, 0..) |peak, index| {
        const low = if (std.math.isFinite(peak.minimum)) peak.minimum else 0;
        const high = if (std.math.isFinite(peak.maximum)) peak.maximum else 0;
        minima[index] = @min(low, high);
        maxima[index] = @max(low, high);
    }
    return resultFromFloatBase(
        allocator,
        info.purpose,
        if (info.resolved_backend == BACKEND_ACCELERATE) BACKEND_ACCELERATE else BACKEND_PORTABLE,
        info.sample_rate,
        info.frame_count,
        info.source_channel_count,
        info.rendered_channel_count,
        info.source_file_size,
        info.source_mtime_ns,
        info.source_content_hash,
        (info.flags & RESULT_LOUDNESS_COMPLETE) != 0,
        if ((info.flags & RESULT_LUFS_VALID) != 0 and std.math.isFinite(info.integrated_lufs)) info.integrated_lufs else null,
        if ((info.flags & RESULT_SAMPLE_PEAK_VALID) != 0 and std.math.isFinite(info.sample_peak_dbfs)) info.sample_peak_dbfs else null,
        minima,
        maxima,
        bucket_count,
    );
}

fn tierLevel(result: *const Result, tier: u32) !Level {
    if (tier == TIER_UNIVERSAL) return result.levels[0];
    if (tier == TIER_DETAILED and result.purpose == PURPOSE_DETAILED) return result.levels[result.levels.len - 1];
    return error.InvalidArgument;
}

pub fn serializedSize(result: *const Result, tier: u32) !usize {
    if ((result.flags & RESULT_LOUDNESS_COMPLETE) == 0) return error.InvalidState;
    const level = try tierLevel(result, tier);
    return WVT3_HEADER_BYTES + level.codes.len + WVT3_CHECKSUM_BYTES;
}

pub fn serialize(result: *const Result, tier: u32, output: []u8) !usize {
    const required = try serializedSize(result, tier);
    if (output.len < required) return error.BufferTooSmall;
    const level = try tierLevel(result, tier);
    writeU32(output, 0, WVT3_MAGIC);
    writeU32(output, 4, WVT3_FORMAT_VERSION);
    writeU32(output, 8, CODEC_VERSION);
    writeU32(output, 12, tier);
    writeU32(output, 16, ANALYZER_VERSION);
    writeI64(output, 20, result.source_file_size);
    writeI64(output, 28, result.source_mtime_ns);
    writeI64(output, 36, result.source_content_hash);
    writeF64(output, 44, result.sample_rate);
    writeI64(output, 52, @intCast(result.frame_count));
    writeU32(output, 60, result.source_channel_count);
    writeU32(output, 64, @intCast(level.bucket_count));
    writeU32(output, 68, result.rendered_channel_count);
    writeF64(output, 72, result.integrated_lufs orelse std.math.nan(f64));
    writeF64(output, 80, result.sample_peak_dbfs orelse std.math.nan(f64));
    @memcpy(output[WVT3_HEADER_BYTES .. WVT3_HEADER_BYTES + level.codes.len], std.mem.sliceAsBytes(level.codes));
    const checksum = checksum64(output[0 .. required - WVT3_CHECKSUM_BYTES]);
    writeU64(output, required - WVT3_CHECKSUM_BYTES, checksum);
    return required;
}

pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) !*Result {
    if (bytes.len < WVT3_HEADER_BYTES + WVT3_CHECKSUM_BYTES or bytes.len > MAX_WVT3_BYTES) return error.CorruptWvt3;
    const stored_checksum = readU64(bytes, bytes.len - WVT3_CHECKSUM_BYTES) catch return error.CorruptWvt3;
    if (stored_checksum != checksum64(bytes[0 .. bytes.len - WVT3_CHECKSUM_BYTES])) return error.CorruptWvt3;
    if ((readU32(bytes, 0) catch return error.CorruptWvt3) != WVT3_MAGIC or (readU32(bytes, 4) catch return error.CorruptWvt3) != WVT3_FORMAT_VERSION or (readU32(bytes, 8) catch return error.CorruptWvt3) != CODEC_VERSION or (readU32(bytes, 16) catch return error.CorruptWvt3) != ANALYZER_VERSION) return error.CorruptWvt3;
    const tier = readU32(bytes, 12) catch return error.CorruptWvt3;
    if (tier != TIER_UNIVERSAL and tier != TIER_DETAILED) return error.CorruptWvt3;
    const source_file_size = readI64(bytes, 20) catch return error.CorruptWvt3;
    const source_mtime_ns = readI64(bytes, 28) catch return error.CorruptWvt3;
    const source_content_hash = readI64(bytes, 36) catch return error.CorruptWvt3;
    const sample_rate = readF64(bytes, 44) catch return error.CorruptWvt3;
    const frame_count_i = readI64(bytes, 52) catch return error.CorruptWvt3;
    const source_channels = readU32(bytes, 60) catch return error.CorruptWvt3;
    const buckets: usize = readU32(bytes, 64) catch return error.CorruptWvt3;
    const rendered_channels: usize = readU32(bytes, 68) catch return error.CorruptWvt3;
    if (source_file_size < 0 or source_mtime_ns < 0 or !std.math.isFinite(sample_rate) or sample_rate < MIN_LOUDNESS_SAMPLE_RATE or sample_rate > 768_000 or frame_count_i <= 0 or source_channels == 0 or source_channels > MAX_CHANNELS or buckets == 0 or buckets > MAX_BUCKETS or rendered_channels == 0 or rendered_channels > 2 or rendered_channels > source_channels) return error.CorruptWvt3;
    const code_count = std.math.mul(usize, buckets, rendered_channels * 2) catch return error.CorruptWvt3;
    if (bytes.len != WVT3_HEADER_BYTES + code_count + WVT3_CHECKSUM_BYTES) return error.CorruptWvt3;
    const base_codes = try allocator.alloc(i8, code_count);
    defer allocator.free(base_codes);
    for (base_codes, bytes[WVT3_HEADER_BYTES .. WVT3_HEADER_BYTES + code_count]) |*code, byte| code.* = @bitCast(byte);
    for (0..rendered_channels) |channel| for (0..buckets) |bucket| {
        const offset = (channel * buckets + bucket) * 2;
        if (base_codes[offset] == std.math.minInt(i8) or base_codes[offset + 1] == std.math.minInt(i8) or base_codes[offset] > base_codes[offset + 1]) return error.CorruptWvt3;
    };
    const base = Level{ .bucket_count = buckets, .rendered_channels = rendered_channels, .codes = base_codes };
    const levels = if (tier == TIER_DETAILED)
        try buildDetailedLevels(allocator, base)
    else blk: {
        const output = try allocator.alloc(Level, 1);
        errdefer allocator.free(output);
        output[0] = .{ .bucket_count = buckets, .rendered_channels = rendered_channels, .codes = try allocator.dupe(i8, base_codes) };
        break :blk output;
    };
    errdefer {
        for (levels) |level| allocator.free(level.codes);
        allocator.free(levels);
    }
    const result = try allocator.create(Result);
    const lufs_raw = readF64(bytes, 72) catch return error.CorruptWvt3;
    const peak_raw = readF64(bytes, 80) catch return error.CorruptWvt3;
    var flags: u32 = RESULT_LOUDNESS_COMPLETE | RESULT_UNIVERSAL_AVAILABLE;
    if (tier == TIER_DETAILED) flags |= RESULT_DETAILED_AVAILABLE;
    if (std.math.isFinite(lufs_raw)) flags |= RESULT_LUFS_VALID;
    if (std.math.isFinite(peak_raw)) flags |= RESULT_SAMPLE_PEAK_VALID;
    result.* = .{
        .allocator = allocator,
        .purpose = if (tier == TIER_DETAILED) PURPOSE_DETAILED else PURPOSE_UNIVERSAL,
        .flags = flags,
        .sample_rate = sample_rate,
        .frame_count = @intCast(frame_count_i),
        .source_channel_count = source_channels,
        .rendered_channel_count = @intCast(rendered_channels),
        .source_file_size = source_file_size,
        .source_mtime_ns = source_mtime_ns,
        .source_content_hash = source_content_hash,
        .integrated_lufs = if (std.math.isFinite(lufs_raw)) lufs_raw else null,
        .sample_peak_dbfs = if (std.math.isFinite(peak_raw)) peak_raw else null,
        .levels = levels,
    };
    return result;
}

pub fn checksum64(bytes: []const u8) u64 {
    var hash: u64 = 0xcbf2_9ce4_8422_2325;
    for (bytes) |byte| {
        hash ^= byte;
        hash *%= 0x0000_0100_0000_01b3;
    }
    return hash;
}

fn writeU32(bytes: []u8, offset: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[offset..][0..4], value, .little);
}
fn writeU64(bytes: []u8, offset: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[offset..][0..8], value, .little);
}
fn writeI64(bytes: []u8, offset: usize, value: i64) void {
    std.mem.writeInt(i64, bytes[offset..][0..8], value, .little);
}
fn writeF64(bytes: []u8, offset: usize, value: f64) void {
    writeU64(bytes, offset, @bitCast(value));
}
fn readU32(bytes: []const u8, offset: usize) !u32 {
    if (offset > bytes.len or bytes.len - offset < 4) return error.CorruptWvt3;
    return std.mem.readInt(u32, bytes[offset..][0..4], .little);
}
fn readU64(bytes: []const u8, offset: usize) !u64 {
    if (offset > bytes.len or bytes.len - offset < 8) return error.CorruptWvt3;
    return std.mem.readInt(u64, bytes[offset..][0..8], .little);
}
fn readI64(bytes: []const u8, offset: usize) !i64 {
    if (offset > bytes.len or bytes.len - offset < 8) return error.CorruptWvt3;
    return std.mem.readInt(i64, bytes[offset..][0..8], .little);
}
fn readF64(bytes: []const u8, offset: usize) !f64 {
    return @bitCast(try readU64(bytes, offset));
}

fn testConfig(frames: u64, channels: u32, purpose: u32, loudness: bool) types.WSWaveformAnalyzerConfig {
    return .{
        .struct_size = @sizeOf(types.WSWaveformAnalyzerConfig),
        .version = types.WS_WAVEFORM_ANALYZER_ABI_VERSION,
        .purpose = purpose,
        .flags = if (loudness) FLAG_LOUDNESS else 0,
        .backend = BACKEND_PORTABLE,
        .reserved0 = 0,
        .sample_rate = 48_000,
        .total_frames = frames,
        .channel_count = channels,
        .reserved1 = 0,
        .source_file_size = 1,
        .source_mtime_ns = 1,
        .source_content_hash = 1,
        .reserved = .{ 0, 0 },
    };
}

fn testPush(analyzer: *Analyzer, planes: []const []const f32, offset: usize, count: usize) !void {
    var pointers: [8]?[*]const f32 = undefined;
    for (planes, 0..) |plane, channel| pointers[channel] = plane[offset..].ptr;
    try analyzer.push(.{
        .struct_size = @sizeOf(types.WSWaveformPCMBuffer),
        .version = types.WS_WAVEFORM_PCM_BUFFER_VERSION,
        .layout = LAYOUT_PLANAR,
        .channel_count = @intCast(planes.len),
        .frame_count = count,
        .interleaved = null,
        .planes = &pointers,
        .reserved = .{ 0, 0 },
    });
}

test "bucket-range extrema and sample peak match per-frame reduction" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(91);
    for ([_]struct { frames: usize, purpose: u32 }{
        .{ .frames = 10_007, .purpose = PURPOSE_DETAILED },
        .{ .frames = 1_500, .purpose = PURPOSE_DETAILED },
        .{ .frames = 100_003, .purpose = PURPOSE_UNIVERSAL },
    }) |case| {
        var storage: [3][]f32 = undefined;
        for (&storage) |*plane| plane.* = try allocator.alloc(f32, case.frames);
        defer for (storage) |plane| allocator.free(plane);
        for (storage) |plane| for (plane) |*sample| {
            sample.* = random.random().float(f32) * 2 - 1;
        };
        storage[0][17] = std.math.nan(f32);
        storage[1][case.frames / 2] = std.math.inf(f32);
        storage[2][case.frames - 1] = 1.5; // Peak only: channel 3 is not rendered.
        const planes = [_][]const f32{ storage[0], storage[1], storage[2] };

        const analyzer = try Analyzer.create(allocator, testConfig(case.frames, 3, case.purpose, true));
        defer analyzer.deinit();
        var offset: usize = 0;
        for ([_]usize{ 1, 333, 4096, 1023 }) |chunk| {
            const count = @min(chunk, case.frames - offset);
            if (count == 0) break;
            try testPush(analyzer, &planes, offset, count);
            offset += count;
        }
        while (offset < case.frames) {
            const count = @min(32_768, case.frames - offset);
            try testPush(analyzer, &planes, offset, count);
            offset += count;
        }

        const buckets = analyzer.base_bucket_count;
        const minima = try allocator.alloc(f32, buckets * 2);
        defer allocator.free(minima);
        const maxima = try allocator.alloc(f32, buckets * 2);
        defer allocator.free(maxima);
        @memset(minima, std.math.inf(f32));
        @memset(maxima, -std.math.inf(f32));
        var peak: f32 = 0;
        for (0..case.frames) |frame| {
            const bucket = frame * buckets / case.frames;
            for (planes, 0..) |plane, channel| {
                const sample = if (std.math.isFinite(plane[frame])) plane[frame] else 0;
                peak = @max(peak, @abs(sample));
                if (channel >= 2) continue;
                minima[channel * buckets + bucket] = @min(minima[channel * buckets + bucket], sample);
                maxima[channel * buckets + bucket] = @max(maxima[channel * buckets + bucket], sample);
            }
        }
        try std.testing.expectEqualSlices(f32, minima, analyzer.minima);
        try std.testing.expectEqualSlices(f32, maxima, analyzer.maxima);
        try std.testing.expectEqual(@as(f32, 1.5), analyzer.sample_peak);
        try std.testing.expectEqual(peak, analyzer.sample_peak);
        for (analyzer.touched) |touched| try std.testing.expect(touched);
    }
}

test "integrated loudness matches EBU Tech 3341 reference signals" {
    // Stereo 1 kHz sines; levels are dBFS peak per channel. Cases 1, 2 and 3
    // (relative gating) must read their nominal loudness within 0.1 LU.
    const allocator = std.testing.allocator;
    const Segment = struct { dbfs: f64, seconds: usize };
    const cases = [_]struct { segments: []const Segment, expected: f64 }{
        .{ .segments = &.{.{ .dbfs = -23, .seconds = 20 }}, .expected = -23 },
        .{ .segments = &.{.{ .dbfs = -33, .seconds = 20 }}, .expected = -33 },
        .{ .segments = &.{ .{ .dbfs = -36, .seconds = 10 }, .{ .dbfs = -23, .seconds = 60 }, .{ .dbfs = -36, .seconds = 10 } }, .expected = -23 },
        // Loud first, so the lazily zeroed histogram range grows downward.
        .{ .segments = &.{ .{ .dbfs = -23, .seconds = 60 }, .{ .dbfs = -36, .seconds = 10 } }, .expected = -23 },
    };
    const chunk = 32_768;
    const buffer = try allocator.alloc(f32, chunk);
    defer allocator.free(buffer);
    for (cases) |case| {
        var total: usize = 0;
        for (case.segments) |segment| total += segment.seconds * 48_000;
        const analyzer = try Analyzer.create(allocator, testConfig(total, 2, PURPOSE_DETAILED, true));
        defer analyzer.deinit();
        var frame: usize = 0;
        while (frame < total) {
            const count = @min(chunk, total - frame);
            for (buffer[0..count], frame..) |*sample, index| {
                var boundary: usize = 0;
                var amplitude: f64 = 0;
                for (case.segments) |segment| {
                    boundary += segment.seconds * 48_000;
                    if (index < boundary) {
                        amplitude = std.math.pow(f64, 10, segment.dbfs / 20);
                        break;
                    }
                }
                sample.* = @floatCast(amplitude * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(index)) / 48_000));
            }
            const planes = [_][]const f32{ buffer, buffer };
            try testPush(analyzer, &planes, 0, count);
            frame += count;
        }
        const result = try analyzer.finish();
        defer result.deinit();
        try std.testing.expectApproxEqAbs(case.expected, result.integrated_lufs.?, 0.1);
    }

    // A 300 ms one-shot has no 400 ms gating block: it allocates no histogram
    // and reads the ungated stream loudness.
    const short = 14_400;
    const analyzer = try Analyzer.create(allocator, testConfig(short, 2, PURPOSE_DETAILED, true));
    defer analyzer.deinit();
    try std.testing.expectEqual(@as(usize, 0), analyzer.loudness.?.counts.len);
    const amplitude = std.math.pow(f64, 10, -23.0 / 20.0);
    for (buffer[0..short], 0..) |*sample, index| sample.* = @floatCast(amplitude * @sin(2 * std.math.pi * 1000 * @as(f64, @floatFromInt(index)) / 48_000));
    const planes = [_][]const f32{ buffer[0..short], buffer[0..short] };
    try testPush(analyzer, &planes, 0, short);
    const result = try analyzer.finish();
    defer result.deinit();
    try std.testing.expectApproxEqAbs(@as(f64, -23), result.integrated_lufs.?, 0.2);
}
