const std = @import("std");
const clap_audio = @import("clap_audio.zig");
const query_cancel = @import("query.zig");

pub const ALGORITHM_KEY = "ws-landmark-full-16k-sinc32-fft1024-hop256-local2x3-fan3-qf4-qdt2-fuzzy1-v3";
pub const FFT_SIZE: usize = 1024;
pub const HOP_SIZE: usize = 256;
pub const MIN_BIN: usize = 5; // Approximately 78 Hz at 16 kHz.
pub const MAX_BIN: usize = 480; // Approximately 7.5 kHz.
pub const MAX_PEAKS_PER_FRAME: usize = 4;
pub const FAN_OUT: usize = 3;
pub const MIN_TARGET_DELTA: usize = 2;
pub const MAX_TARGET_DELTA: usize = 32;
pub const MAX_LANDMARKS: usize = 100_000;
pub const SELECTOR_COUNT: usize = 96;

pub const Landmark = packed struct {
    hash: u32,
    frame: u32,
};

pub const Match = struct {
    score_ppm: u32 = 0,
    aligned: u32 = 0,
    offset_frames: i32 = 0,

    pub fn highConfidence(self: Match) bool {
        return self.aligned >= 6 and self.score_ppm >= 120_000;
    }
};

const Peak = struct {
    bin: u16,
    power: f32,
};

pub fn fromFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]Landmark {
    var reader = try clap_audio.CoreSharedDecoder.initFingerprint(allocator, io, path);
    defer reader.deinit();
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();
    var samples: [4096]f32 = undefined;
    while (true) {
        const count = try reader.nextFingerprint(&samples);
        if (count == 0) break;
        try analyzer.push(samples[0..count]);
    }
    return analyzer.finish();
}

pub fn fromSamples(allocator: std.mem.Allocator, samples: []const f32) ![]Landmark {
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();
    try analyzer.push(samples);
    return analyzer.finish();
}

/// Complete-timeline v3 extraction with bounded PCM overlap, five spectral
/// rows, and delayed peak/landmark emission. Only the bounded output grows.
pub const Analyzer = struct {
    allocator: std.mem.Allocator,
    pcm: [FFT_SIZE]f32 = undefined,
    filled: usize = 0,
    frame_count: usize = 0,
    powers: [5 * (MAX_BIN - MIN_BIN + 1)]f32 = undefined,
    real: [FFT_SIZE]f64 = undefined,
    imag: [FFT_SIZE]f64 = undefined,
    window: [FFT_SIZE]f64 = undefined,
    peaks: [MAX_TARGET_DELTA + 1][MAX_PEAKS_PER_FRAME]Peak = undefined,
    peak_counts: [MAX_TARGET_DELTA + 1]u8 = @splat(0),
    landmarks: std.ArrayList(Landmark) = .empty,
    finished: bool = false,

    pub fn init(allocator: std.mem.Allocator) Analyzer {
        var self: Analyzer = .{ .allocator = allocator };
        for (&self.window, 0..) |*value, i| {
            const phase = 2.0 * std.math.pi * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(FFT_SIZE));
            value.* = 0.5 - 0.5 * @cos(phase);
        }
        return self;
    }

    pub fn deinit(self: *Analyzer) void {
        self.landmarks.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn push(self: *Analyzer, samples: []const f32) !void {
        if (self.finished) return error.InvalidFingerprintState;
        var offset: usize = 0;
        while (offset < samples.len) {
            try query_cancel.check();
            const count = @min(samples.len - offset, FFT_SIZE - self.filled);
            for (samples[offset..][0..count]) |sample| if (!std.math.isFinite(sample)) return error.NonFiniteSample;
            @memcpy(self.pcm[self.filled..][0..count], samples[offset..][0..count]);
            self.filled += count;
            offset += count;
            if (self.filled < FFT_SIZE) continue;
            try self.processFrame();
            std.mem.copyForwards(f32, self.pcm[0 .. FFT_SIZE - HOP_SIZE], self.pcm[HOP_SIZE..]);
            self.filled -= HOP_SIZE;
        }
    }

    fn processFrame(self: *Analyzer) !void {
        const bin_count = MAX_BIN - MIN_BIN + 1;
        const lookahead = self.frame_count;
        for (0..FFT_SIZE) |i| {
            self.real[i] = @as(f64, self.pcm[i]) * self.window[i];
            self.imag[i] = 0;
        }
        fft(&self.real, &self.imag);
        for (MIN_BIN..MAX_BIN + 1) |bin| {
            const magnitude = self.real[bin] * self.real[bin] + self.imag[bin] * self.imag[bin];
            self.powers[(lookahead % 5) * bin_count + bin - MIN_BIN] = @floatCast(magnitude);
        }
        self.frame_count += 1;
        if (lookahead >= 2) try self.processPeak(lookahead - 2, self.frame_count);
    }

    fn processPeak(self: *Analyzer, frame: usize, frame_count: usize) !void {
        const bin_count = MAX_BIN - MIN_BIN + 1;
        const slot = frame % self.peaks.len;
        self.peak_counts[slot] = 0;
        const row = self.powers[(frame % 5) * bin_count ..][0..bin_count];
        var mean: f64 = 0;
        for (row) |value| mean += value;
        mean /= @as(f64, @floatFromInt(row.len));
        const threshold: f32 = @floatCast(mean * 2.5 + 1e-18);
        for (0..bin_count) |relative_bin| {
            const value = row[relative_bin];
            if (value < threshold or !isLocalMaximum(&self.powers, frame_count, bin_count, frame, relative_bin, value)) continue;
            insertPeak(&self.peaks[slot], &self.peak_counts[slot], .{ .bin = @intCast(relative_bin + MIN_BIN), .power = value });
        }
        if (frame >= MAX_TARGET_DELTA) try emitLandmarks(self.allocator, &self.landmarks, &self.peaks, &self.peak_counts, frame - MAX_TARGET_DELTA, frame_count);
    }

    pub fn finish(self: *Analyzer) ![]Landmark {
        if (self.finished) return error.InvalidFingerprintState;
        self.finished = true;
        try query_cancel.check();
        if (self.frame_count == 0) return error.AudioTooShortForFingerprint;
        // Flush the two lookahead rows and 32 delayed anchor frames with exactly
        // the clipped tail neighborhoods used by the original batch algorithm.
        for (self.frame_count -| 2..self.frame_count) |frame| try self.processPeak(frame, self.frame_count);
        for (self.frame_count -| MAX_TARGET_DELTA..self.frame_count) |anchor| {
            try query_cancel.check();
            try emitLandmarks(self.allocator, &self.landmarks, &self.peaks, &self.peak_counts, anchor, self.frame_count);
        }
        if (self.landmarks.items.len < 6) return error.InsufficientFingerprintDetail;
        std.mem.sort(Landmark, self.landmarks.items, {}, landmarkLessThan);
        return self.landmarks.toOwnedSlice(self.allocator);
    }
};

fn emitLandmarks(allocator: std.mem.Allocator, landmarks: *std.ArrayList(Landmark), peaks: *const [MAX_TARGET_DELTA + 1][MAX_PEAKS_PER_FRAME]Peak, counts: *const [MAX_TARGET_DELTA + 1]u8, anchor_frame: usize, frame_count: usize) !void {
    for (peaks[anchor_frame % peaks.len][0..counts[anchor_frame % peaks.len]]) |anchor| {
        var emitted: usize = 0;
        const end = @min(frame_count, anchor_frame + MAX_TARGET_DELTA + 1);
        var target_frame = anchor_frame + MIN_TARGET_DELTA;
        while (target_frame < end and emitted < FAN_OUT) : (target_frame += 1) {
            for (peaks[target_frame % peaks.len][0..counts[target_frame % peaks.len]]) |target| {
                if (emitted == FAN_OUT) break;
                if (landmarks.items.len == MAX_LANDMARKS) return error.FingerprintTooLarge;
                try landmarks.append(allocator, .{ .hash = landmarkHash(anchor.bin, target.bin, target_frame - anchor_frame), .frame = @intCast(anchor_frame) });
                emitted += 1;
            }
        }
    }
}

const Twiddle = struct { real: [FFT_SIZE]f64, imag: [FFT_SIZE]f64 };

/// Rotation factors for each stage, at index `len / 2 + offset`. Stored
/// fingerprints depend on the exact rounding of this recurrence, so it must
/// not be replaced by more accurate per-entry sines.
const twiddles: Twiddle = blk: {
    @setEvalBranchQuota(20_000);
    var table: Twiddle = .{ .real = @splat(0), .imag = @splat(0) };
    var len: usize = 2;
    while (len <= FFT_SIZE) : (len <<= 1) {
        const angle: f64 = -2.0 * std.math.pi / @as(f64, @floatFromInt(len));
        const step_real = @cos(angle);
        const step_imag = @sin(angle);
        var real: f64 = 1;
        var imag: f64 = 0;
        for (len / 2..len) |index| {
            table.real[index] = real;
            table.imag[index] = imag;
            const next = real * step_real - imag * step_imag;
            imag = real * step_imag + imag * step_real;
            real = next;
        }
    }
    break :blk table;
};

/// In-place 1,024-point forward FFT shared with spectral inspection.
pub fn fft(real: *[FFT_SIZE]f64, imag: *[FFT_SIZE]f64) void {
    var j: usize = 0;
    for (1..FFT_SIZE) |i| {
        var bit = FFT_SIZE >> 1;
        while (j & bit != 0) : (bit >>= 1) j ^= bit;
        j ^= bit;
        if (i < j) {
            std.mem.swap(f64, &real[i], &real[j]);
            std.mem.swap(f64, &imag[i], &imag[j]);
        }
    }
    comptime var len: usize = 2;
    inline while (len <= FFT_SIZE) : (len <<= 1) butterflies(len, real, imag);
}

fn butterflies(comptime len: usize, real: *[FFT_SIZE]f64, imag: *[FFT_SIZE]f64) void {
    const half = len / 2;
    const lanes = @min(half, 4);
    const V = @Vector(lanes, f64);
    var base: usize = 0;
    while (base < FFT_SIZE) : (base += len) {
        var offset: usize = 0;
        while (offset < half) : (offset += lanes) {
            const even = base + offset;
            const odd = even + half;
            const wr: V = twiddles.real[half + offset ..][0..lanes].*;
            const wi: V = twiddles.imag[half + offset ..][0..lanes].*;
            const odd_real: V = real[odd..][0..lanes].*;
            const odd_imag: V = imag[odd..][0..lanes].*;
            const even_real: V = real[even..][0..lanes].*;
            const even_imag: V = imag[even..][0..lanes].*;
            const vr = odd_real * wr - odd_imag * wi;
            const vi = odd_real * wi + odd_imag * wr;
            real[even..][0..lanes].* = even_real + vr;
            imag[even..][0..lanes].* = even_imag + vi;
            real[odd..][0..lanes].* = even_real - vr;
            imag[odd..][0..lanes].* = even_imag - vi;
        }
    }
}

fn isLocalMaximum(powers: []const f32, frame_count: usize, bin_count: usize, frame: usize, bin: usize, value: f32) bool {
    const first_frame = frame -| 2;
    const last_frame = @min(frame_count - 1, frame + 2);
    const first_bin = bin -| 3;
    const last_bin = @min(bin_count - 1, bin + 3);
    for (first_frame..last_frame + 1) |other_frame| {
        for (first_bin..last_bin + 1) |other_bin| {
            if (other_frame == frame and other_bin == bin) continue;
            const other = powers[(other_frame % 5) * bin_count + other_bin];
            if (other > value) return false;
            if (other == value and (other_frame < frame or (other_frame == frame and other_bin < bin))) return false;
        }
    }
    return true;
}

fn insertPeak(dest: *[MAX_PEAKS_PER_FRAME]Peak, count: *u8, peak: Peak) void {
    var position: usize = 0;
    const used: usize = count.*;
    while (position < used and (dest[position].power > peak.power or (dest[position].power == peak.power and dest[position].bin < peak.bin))) : (position += 1) {}
    if (position >= MAX_PEAKS_PER_FRAME) return;
    const new_count = @min(used + 1, MAX_PEAKS_PER_FRAME);
    var i = new_count;
    while (i > position + 1) {
        i -= 1;
        dest[i] = dest[i - 1];
    }
    dest[position] = peak;
    count.* = @intCast(new_count);
}

test "rolling spectrogram preserves the v3 fingerprint bytes" {
    const allocator = std.testing.allocator;
    const samples = try allocator.alloc(f32, 30 * 16000);
    defer allocator.free(samples);
    var random = std.Random.DefaultPrng.init(42);
    for (samples) |*sample| sample.* = random.random().float(f32) * 2 - 1;
    const landmarks = try fromSamples(allocator, samples);
    defer allocator.free(landmarks);
    const blob = try serializeRaw(allocator, landmarks);
    defer allocator.free(blob);
    try std.testing.expectEqual(@as(usize, 22404), landmarks.len);
    try std.testing.expectEqual(@as(u64, 0x4077abbfe9e0262d), std.hash.Wyhash.hash(0, blob));
}

fn landmarkHash(anchor_bin: u16, target_bin: u16, delta: usize) u32 {
    const q1: u32 = @intCast(@min(@as(usize, anchor_bin / 4), 255));
    const q2: u32 = @intCast(@min(@as(usize, target_bin / 4), 255));
    const qdt: u32 = @intCast(@min(delta / 2, 63));
    return packHash(q1, q2, qdt);
}

fn packHash(q1: u32, q2: u32, qdt: u32) u32 {
    return q1 | (q2 << 8) | (qdt << 16);
}

pub fn neighborHashes(hash: u32, output: *[27]u32) []const u32 {
    const q1: i32 = @intCast(hash & 0xff);
    const q2: i32 = @intCast((hash >> 8) & 0xff);
    const qdt: i32 = @intCast((hash >> 16) & 0x3f);
    var count: usize = 0;
    const deltas = [_]i32{ -1, 0, 1 };
    for (deltas) |d1| for (deltas) |d2| for (deltas) |dt| {
        const n1 = q1 + d1;
        const n2 = q2 + d2;
        const ndt = qdt + dt;
        if (n1 < 0 or n1 > 255 or n2 < 0 or n2 > 255 or ndt < 0 or ndt > 63) continue;
        output[count] = packHash(@intCast(n1), @intCast(n2), @intCast(ndt));
        count += 1;
    };
    std.mem.sort(u32, output[0..count], {}, std.sort.asc(u32));
    return output[0..count];
}

fn landmarkLessThan(_: void, a: Landmark, b: Landmark) bool {
    if (a.hash != b.hash) return a.hash < b.hash;
    return a.frame < b.frame;
}

/// Weakest match a caller still uses. A reference that cannot reach it stops
/// early with some match below the floor, not necessarily its best one.
pub const MatchFloor = struct {
    aligned: u32 = 0,
    score_ppm: u32 = 0,
};

/// Reusable query-side index and scratch space for comparing one query
/// fingerprint against many stored references in `scoreLandmarks`.
///
/// Landmarks vote for time offsets, and a query or reference landmark counts
/// once per offset. Counting every vote first gives each offset an upper bound
/// from a flat array; only offsets that can still win are counted exactly.
pub const CompareScratch = struct {
    const SAMPLES = 16;
    /// Landmark hashes use 22 bits: two 8-bit bins and a 6-bit time delta.
    const ROWS = 1 << 14;
    /// About four hours of hops; stored fingerprints cover at most 300 seconds.
    const MAX_FRAME: u32 = 1 << 20;
    const MAX_RETAINED_ITEMS: usize = 1 << 18;

    /// Landmarks sharing one hash, sampled evenly when there are too many.
    const Group = struct { start: u32, len: u32 };
    /// Query landmarks a reference hash may match, by anchor bin.
    const Row = [257]u32;
    const NO_ROW = std.math.maxInt(u32);
    /// One vote for a contending offset; `reference` is
    /// `run start << 8 | query sample << 4 | reference sample`.
    const Vote = struct { bucket: u32, group: u32, reference: u32 };

    allocator: std.mem.Allocator,
    query_len: usize,
    max_query_frame: u32,
    groups: []Group,
    /// Every sampled query landmark is listed under each hash of its fuzzy
    /// neighborhood, so a reference hash needs one lookup: `row_of` maps its
    /// (time delta, target bin) to a row of entry offsets.
    row_of: []u32,
    rows: []Row,
    entry_frames: []u32,
    /// Query group and sample (`group << 4 | sample`) of each entry.
    entry_sources: []u32,
    counts: std.ArrayList(u32) = .empty,
    votes: std.ArrayList(Vote) = .empty,
    votes_by_group: std.ArrayList(Vote) = .empty,
    /// Next output position per query group, then per contending offset.
    positions: std.ArrayList(u32) = .empty,
    query_seen: []u32,
    reference_seen: std.ArrayList(u32) = .empty,

    pub fn init(allocator: std.mem.Allocator, query: []const Landmark) !CompareScratch {
        var groups: std.ArrayList(Group) = .empty;
        errdefer groups.deinit(allocator);
        const row_of = try allocator.alloc(u32, ROWS);
        errdefer allocator.free(row_of);
        @memset(row_of, NO_ROW);
        var rows: std.ArrayList(Row) = .empty;
        errdefer rows.deinit(allocator);
        var max_frame: u32 = 0;
        var start: usize = 0;
        while (start < query.len) {
            try query_cancel.check();
            const end = runEnd(query, start);
            const group = Group{ .start = @intCast(start), .len = @intCast(end - start) };
            try groups.append(allocator, group);
            const count: u32 = @min(group.len, SAMPLES);
            for (0..count) |sample| {
                const frame = query[sampledIndex(group, sample)].frame;
                if (frame <= MAX_FRAME) max_frame = @max(max_frame, frame);
            }
            var storage: [27]u32 = undefined;
            for (neighborHashes(query[start].hash, &storage)) |hash| {
                const row = &row_of[hash >> 8];
                if (row.* == NO_ROW) {
                    row.* = @intCast(rows.items.len);
                    try rows.append(allocator, @splat(0));
                }
                rows.items[row.*][hash & 0xff] += count;
            }
            start = end;
        }
        // Counts become end offsets, then entries fill each cell backwards.
        var total: u32 = 0;
        for (rows.items) |*row| for (row) |*cell| {
            total += cell.*;
            cell.* = total;
        };
        const entry_frames = try allocator.alloc(u32, total);
        errdefer allocator.free(entry_frames);
        const entry_sources = try allocator.alloc(u32, total);
        errdefer allocator.free(entry_sources);
        for (groups.items, 0..) |group, index| {
            if (index % 256 == 0) try query_cancel.check();
            var storage: [27]u32 = undefined;
            for (neighborHashes(query[group.start].hash, &storage)) |hash| {
                const cell = &rows.items[row_of[hash >> 8]][hash & 0xff];
                // Backwards, so each group's samples end up ascending.
                var sample: usize = @min(group.len, SAMPLES);
                while (sample > 0) {
                    sample -= 1;
                    cell.* -= 1;
                    entry_frames[cell.*] = query[sampledIndex(group, sample)].frame;
                    entry_sources[cell.*] = @intCast(index << 4 | sample);
                }
            }
        }
        const query_seen = try allocator.alloc(u32, query.len);
        errdefer allocator.free(query_seen);
        return .{
            .allocator = allocator,
            .query_len = query.len,
            .max_query_frame = max_frame,
            .groups = try groups.toOwnedSlice(allocator),
            .row_of = row_of,
            .rows = try rows.toOwnedSlice(allocator),
            .entry_frames = entry_frames,
            .entry_sources = entry_sources,
            .query_seen = query_seen,
        };
    }

    pub fn deinit(self: *CompareScratch) void {
        self.allocator.free(self.groups);
        self.allocator.free(self.row_of);
        self.allocator.free(self.rows);
        self.allocator.free(self.entry_frames);
        self.allocator.free(self.entry_sources);
        self.allocator.free(self.query_seen);
        self.counts.deinit(self.allocator);
        self.votes.deinit(self.allocator);
        self.votes_by_group.deinit(self.allocator);
        self.positions.deinit(self.allocator);
        self.reference_seen.deinit(self.allocator);
        self.* = undefined;
    }

    fn runEnd(landmarks: []const Landmark, start: usize) usize {
        var end = start + 1;
        while (end < landmarks.len and landmarks[end].hash == landmarks[start].hash) : (end += 1) {}
        return end;
    }

    fn sampledIndex(group: Group, sample: usize) usize {
        return group.start + sampledOccurrence(group.len, @min(group.len, SAMPLES), sample);
    }

    /// Offsets are quantized to two frames and shifted so none is negative.
    fn bucketBase(self: *const CompareScratch) u32 {
        return (self.max_query_frame + 1) / 2;
    }

    /// Walks every vote. Counting fills `counts`; collecting keeps the
    /// votes for offsets that received at least `contender`.
    fn walk(self: *CompareScratch, reference: []const Landmark, comptime collect: bool, contender: u32) !void {
        const counts = self.counts.items;
        const shift = self.bucketBase() * 2;
        var frames: [SAMPLES]u32 = undefined;
        var samples: [SAMPLES]u8 = undefined;
        var start: usize = 0;
        var runs: usize = 0;
        while (start < reference.len) : (runs += 1) {
            const hash = reference[start].hash;
            const end = runEnd(reference, start);
            const group = Group{ .start = @intCast(start), .len = @intCast(end - start) };
            start = end;
            if (runs % 256 == 0) try query_cancel.check();
            if (hash >> 22 != 0) continue;
            const row = self.row_of[hash >> 8];
            if (row == NO_ROW) continue;
            const first = self.rows[row][hash & 0xff];
            const last = self.rows[row][(hash & 0xff) + 1];
            if (first == last) continue;
            var used: usize = 0;
            for (0..@min(group.len, SAMPLES)) |sample| {
                const frame = reference[sampledIndex(group, sample)].frame;
                if (frame > MAX_FRAME) continue;
                frames[used] = frame + shift;
                samples[used] = @intCast(sample);
                used += 1;
            }
            for (self.entry_frames[first..last], self.entry_sources[first..last]) |query_frame, source| {
                if (query_frame > MAX_FRAME) continue;
                for (frames[0..used], samples[0..used]) |frame, sample| {
                    const bucket = (frame - query_frame) / 2;
                    if (!collect) {
                        counts[bucket] += 1;
                    } else if (counts[bucket] >= contender) try self.votes.append(self.allocator, .{
                        .bucket = bucket,
                        .group = source >> 4,
                        .reference = group.start << 8 | (source & 15) << 4 | sample,
                    });
                }
            }
        }
    }

    /// Puts votes in the order they are considered: offset, query group,
    /// reference hash, query sample, reference sample. `walk` emits the last
    /// three in order, so two stable counting passes finish the job.
    fn orderVotes(self: *CompareScratch, minimum: u32) !void {
        const count = self.votes.items.len;
        try self.votes_by_group.resize(self.allocator, count);
        try self.positions.resize(self.allocator, self.groups.len + 1);
        @memset(self.positions.items, 0);
        const by_group = self.positions.items;
        for (self.votes.items) |vote| by_group[vote.group + 1] += 1;
        for (1..by_group.len) |i| by_group[i] += by_group[i - 1];
        for (self.votes.items) |vote| {
            self.votes_by_group.items[by_group[vote.group]] = vote;
            by_group[vote.group] += 1;
        }
        try self.positions.resize(self.allocator, self.counts.items.len);
        var next: u32 = 0;
        for (self.counts.items, self.positions.items) |votes, *position| {
            position.* = next;
            if (votes >= minimum) next += votes;
        }
        for (self.votes_by_group.items) |vote| {
            self.votes.items[self.positions.items[vote.bucket]] = vote;
            self.positions.items[vote.bucket] += 1;
        }
    }

    /// Exact score of the best offset whose vote count reaches `minimum`.
    fn bestAmong(self: *CompareScratch, reference: []const Landmark, minimum: u32) !Match {
        self.votes.clearRetainingCapacity();
        try self.walk(reference, true, minimum);
        try self.orderVotes(minimum);
        @memset(self.query_seen, std.math.maxInt(u32));
        try self.reference_seen.resize(self.allocator, reference.len);
        @memset(self.reference_seen.items, std.math.maxInt(u32));
        var best = Match{};
        var index: usize = 0;
        while (index < self.votes.items.len) {
            try query_cancel.check();
            const bucket = self.votes.items[index].bucket;
            var aligned: u32 = 0;
            while (index < self.votes.items.len and self.votes.items[index].bucket == bucket) : (index += 1) {
                const vote = self.votes.items[index];
                const run = vote.reference >> 8;
                const query_index = sampledIndex(self.groups[vote.group], vote.reference >> 4 & 15);
                const reference_index = sampledIndex(.{ .start = run, .len = @intCast(runEnd(reference, run) - run) }, vote.reference & 15);
                if (self.query_seen[query_index] == bucket or self.reference_seen.items[reference_index] == bucket) continue;
                self.query_seen[query_index] = bucket;
                self.reference_seen.items[reference_index] = bucket;
                aligned += 1;
            }
            const offset: i32 = (@as(i32, @intCast(bucket)) - @as(i32, @intCast(self.bucketBase()))) * 2;
            if (aligned > best.aligned or (aligned == best.aligned and offset < best.offset_frames)) {
                best.aligned = aligned;
                best.offset_frames = offset;
            }
        }
        for ([_]*std.ArrayList(Vote){ &self.votes, &self.votes_by_group }) |list| {
            if (list.capacity > MAX_RETAINED_ITEMS) list.clearAndFree(self.allocator);
        }
        return best;
    }

    pub fn compare(self: *CompareScratch, reference: []const Landmark, floor: MatchFloor) !Match {
        if (self.query_len == 0 or reference.len == 0) return .{};
        const denominator: u64 = @min(self.query_len, reference.len);
        const needed: u32 = @intCast(@max(1, floor.aligned, (floor.score_ppm * denominator + 999_999) / 1_000_000));
        var max_frame: u32 = 0;
        for (reference) |landmark| if (landmark.frame <= MAX_FRAME) {
            max_frame = @max(max_frame, landmark.frame);
        };
        try self.counts.resize(self.allocator, self.bucketBase() + max_frame / 2 + 1);
        @memset(self.counts.items, 0);
        try self.walk(reference, false, 0);
        const most = std.mem.max(u32, self.counts.items);
        if (most < needed) return .{};
        // Counting each landmark once lowers a real peak somewhat. Offsets with
        // fewer votes than the exact winner cannot beat it.
        const contending = @max(needed, most - most / 3);
        var best = try self.bestAmong(reference, contending);
        if (best.aligned < contending and contending > needed) best = try self.bestAmong(reference, @max(best.aligned, needed));
        best.score_ppm = @intCast(@min(@as(u64, 1_000_000), @as(u64, best.aligned) * 1_000_000 / denominator));
        return best;
    }
};

pub fn compare(allocator: std.mem.Allocator, query: []const Landmark, reference: []const Landmark) !Match {
    if (query.len == 0 or reference.len == 0) return .{};
    var scratch = try CompareScratch.init(allocator, query);
    defer scratch.deinit();
    return scratch.compare(reference, .{});
}

fn sampledOccurrence(total: usize, sampled: usize, index: usize) usize {
    if (sampled <= 1 or total <= 1) return 0;
    return index * (total - 1) / (sampled - 1);
}

pub fn selectors(allocator: std.mem.Allocator, landmarks: []const Landmark) ![]u32 {
    var unique: std.ArrayList(u32) = .empty;
    defer unique.deinit(allocator);
    var previous: ?u32 = null;
    for (landmarks) |landmark| {
        try query_cancel.check();
        if (previous == null or previous.? != landmark.hash) try unique.append(allocator, landmark.hash);
        previous = landmark.hash;
    }
    std.mem.sort(u32, unique.items, {}, struct {
        fn lessThan(_: void, a: u32, b: u32) bool {
            return mixed(a) < mixed(b);
        }
        fn mixed(value: u32) u32 {
            var x = value;
            x ^= x >> 16;
            x *%= 0x7feb352d;
            x ^= x >> 15;
            x *%= 0x846ca68b;
            return x ^ (x >> 16);
        }
    }.lessThan);
    return allocator.dupe(u32, unique.items[0..@min(SELECTOR_COUNT, unique.items.len)]);
}

// WFP1 groups sorted hashes and delta-encodes frame positions with bounded
// unsigned LEB128. Legacy raw blobs stay readable; choose raw if it is smaller.
pub fn serialize(allocator: std.mem.Allocator, landmarks: []const Landmark) ![]u8 {
    if (landmarks.len > MAX_LANDMARKS or !std.sort.isSorted(Landmark, landmarks, {}, landmarkLessThan)) return error.InvalidFingerprintBlob;
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendNTimes(allocator, 0, 24);
    var start: usize = 0;
    var previous_hash: u32 = 0;
    while (start < landmarks.len) {
        try query_cancel.check();
        var end = start + 1;
        while (end < landmarks.len and landmarks[end].hash == landmarks[start].hash) : (end += 1) {}
        try appendVarint(allocator, &bytes, landmarks[start].hash - previous_hash);
        try appendVarint(allocator, &bytes, @intCast(end - start));
        var previous_frame: u32 = 0;
        for (landmarks[start..end], start..) |landmark, index| {
            if (index % 1024 == 0) try query_cancel.check();
            try appendVarint(allocator, &bytes, landmark.frame - previous_frame);
            previous_frame = landmark.frame;
        }
        previous_hash = landmarks[start].hash;
        start = end;
    }
    const payload_len = bytes.items.len - 24;
    // The length tag also distinguishes compressed blobs from raw 8-byte pairs.
    while (bytes.items.len % 8 != 1) try bytes.append(allocator, 0);
    if (bytes.items.len >= landmarks.len * 8) return serializeRaw(allocator, landmarks);
    @memcpy(bytes.items[0..4], "WFP1");
    std.mem.writeInt(u32, bytes.items[4..8], 1, .little);
    std.mem.writeInt(u32, bytes.items[8..12], @intCast(landmarks.len), .little);
    std.mem.writeInt(u32, bytes.items[12..16], @intCast(payload_len), .little);
    var checksum = std.hash.Wyhash.init(0);
    checksum.update(bytes.items[0..16]);
    checksum.update(bytes.items[24..][0..payload_len]);
    std.mem.writeInt(u64, bytes.items[16..24], checksum.final(), .little);
    return bytes.toOwnedSlice(allocator);
}

fn appendVarint(allocator: std.mem.Allocator, out: *std.ArrayList(u8), input: u32) !void {
    var value = input;
    while (value >= 128) {
        try out.append(allocator, @as(u8, @truncate(value)) | 0x80);
        value >>= 7;
    }
    try out.append(allocator, @intCast(value));
}

fn readVarint(bytes: []const u8, offset: *usize) !u32 {
    var value: u32 = 0;
    for (0..5) |i| {
        if (offset.* == bytes.len) return error.InvalidFingerprintBlob;
        const b = bytes[offset.*];
        offset.* += 1;
        if (i == 4 and b > 15) return error.InvalidFingerprintBlob;
        value |= @as(u32, b & 0x7f) << @intCast(i * 7);
        if (b & 0x80 == 0) {
            if (i > 0 and b == 0) return error.InvalidFingerprintBlob;
            return value;
        }
    }
    return error.InvalidFingerprintBlob;
}

pub fn deserialize(allocator: std.mem.Allocator, bytes: []const u8) ![]Landmark {
    try query_cancel.check();
    if (bytes.len < 4 or !std.mem.eql(u8, bytes[0..4], "WFP1")) return deserializeRaw(allocator, bytes);
    if (bytes.len < 25 or bytes.len % 8 != 1 or bytes.len > MAX_LANDMARKS * 11 + 32 or std.mem.readInt(u32, bytes[4..8], .little) != 1) return error.InvalidFingerprintBlob;
    const count = std.mem.readInt(u32, bytes[8..12], .little);
    const payload_len = std.mem.readInt(u32, bytes[12..16], .little);
    if (count == 0 or count > MAX_LANDMARKS or payload_len > bytes.len - 24 or bytes.len - 24 - payload_len >= 8) return error.InvalidFingerprintBlob;
    for (bytes[24 + payload_len ..]) |pad| if (pad != 0) return error.InvalidFingerprintBlob;
    const payload = bytes[24..][0..payload_len];
    var checksum = std.hash.Wyhash.init(0);
    checksum.update(bytes[0..16]);
    checksum.update(payload);
    if (checksum.final() != std.mem.readInt(u64, bytes[16..24], .little)) return error.InvalidFingerprintBlob;
    const landmarks = try allocator.alloc(Landmark, count);
    errdefer allocator.free(landmarks);
    var offset: usize = 0;
    var row: usize = 0;
    var previous_hash: u32 = 0;
    while (row < count) {
        try query_cancel.check();
        const delta = try readVarint(payload, &offset);
        if (row > 0 and delta == 0) return error.InvalidFingerprintBlob;
        const hash = std.math.add(u32, previous_hash, delta) catch return error.InvalidFingerprintBlob;
        const group = try readVarint(payload, &offset);
        if (group == 0 or group > count - row) return error.InvalidFingerprintBlob;
        var frame: u32 = 0;
        for (landmarks[row..][0..group], row..) |*landmark, index| {
            if (index % 1024 == 0) try query_cancel.check();
            frame = std.math.add(u32, frame, try readVarint(payload, &offset)) catch return error.InvalidFingerprintBlob;
            landmark.* = .{ .hash = hash, .frame = frame };
        }
        row += group;
        previous_hash = hash;
    }
    if (offset != payload.len) return error.InvalidFingerprintBlob;
    return landmarks;
}

pub fn serializeRaw(allocator: std.mem.Allocator, landmarks: []const Landmark) ![]u8 {
    const bytes = try allocator.alloc(u8, try std.math.mul(usize, landmarks.len, 8));
    for (landmarks, 0..) |landmark, i| {
        std.mem.writeInt(u32, bytes[i * 8 ..][0..4], landmark.hash, .little);
        std.mem.writeInt(u32, bytes[i * 8 + 4 ..][0..4], landmark.frame, .little);
    }
    return bytes;
}

fn deserializeRaw(allocator: std.mem.Allocator, bytes: []const u8) ![]Landmark {
    if (bytes.len % 8 != 0 or bytes.len / 8 > MAX_LANDMARKS) return error.InvalidFingerprintBlob;
    const landmarks = try allocator.alloc(Landmark, bytes.len / 8);
    errdefer allocator.free(landmarks);
    for (landmarks, 0..) |*landmark, i| landmark.* = .{
        .hash = std.mem.readInt(u32, bytes[i * 8 ..][0..4], .little),
        .frame = std.mem.readInt(u32, bytes[i * 8 + 4 ..][0..4], .little),
    };
    if (!std.sort.isSorted(Landmark, landmarks, {}, landmarkLessThan)) return error.InvalidFingerprintBlob;
    return landmarks;
}

test "streamed landmark extraction is invariant to PCM chunk boundaries and cancellation" {
    const allocator = std.testing.allocator;
    const samples = try allocator.alloc(f32, 3 * 16000 + 191);
    defer allocator.free(samples);
    var random = std.Random.DefaultPrng.init(49);
    for (samples) |*sample| sample.* = random.random().float(f32) * 2 - 1;
    const expected = try fromSamples(allocator, samples);
    defer allocator.free(expected);
    for ([_]usize{ 1, 127, 256, 1023, 4096, 8192 }) |chunk| {
        var analyzer = Analyzer.init(allocator);
        defer analyzer.deinit();
        var offset: usize = 0;
        while (offset < samples.len) {
            const end = @min(samples.len, offset + chunk);
            try analyzer.push(samples[offset..end]);
            offset = end;
        }
        const actual = try analyzer.finish();
        defer allocator.free(actual);
        try std.testing.expectEqualSlices(Landmark, expected, actual);
    }
    var request = query_cancel.Request{};
    query_cancel.current = &request;
    defer query_cancel.current = null;
    var analyzer = Analyzer.init(allocator);
    defer analyzer.deinit();
    try analyzer.push(samples[0..2048]);
    request.cancel();
    try std.testing.expectError(error.Cancelled, analyzer.push(samples[2048..]));
    try std.testing.expectError(error.Cancelled, analyzer.finish());
}

test "lossless grouped fingerprint storage preserves legacy landmarks and rejects corruption" {
    const allocator = std.testing.allocator;
    var landmarks: [1000]Landmark = undefined;
    for (&landmarks, 0..) |*landmark, index| landmark.* = .{ .hash = @intCast(index / 25), .frame = @intCast((index % 25) * 150 + (index / 25)) };
    const raw = try serializeRaw(allocator, &landmarks);
    defer allocator.free(raw);
    const compact = try serialize(allocator, &landmarks);
    defer allocator.free(compact);
    try std.testing.expect(compact.len < raw.len / 2);
    for ([_][]const u8{ raw, compact }) |blob| {
        const decoded = try deserialize(allocator, blob);
        defer allocator.free(decoded);
        try std.testing.expectEqualSlices(Landmark, &landmarks, decoded);
        const match = try compare(allocator, &landmarks, decoded);
        try std.testing.expect(match.highConfidence());
    }
    // Every encoded byte, including header/checksum/padding, is validated.
    for (0..compact.len) |index| {
        const original = compact[index];
        compact[index] ^= 1;
        try std.testing.expectError(error.InvalidFingerprintBlob, deserialize(allocator, compact));
        compact[index] = original;
    }
    for (0..compact.len) |length| {
        if (length % 8 == 0 and length < 4) continue; // Empty legacy blob.
        try std.testing.expectError(error.InvalidFingerprintBlob, deserialize(allocator, compact[0..length]));
    }
    // Raw fallback covers tiny/high-entropy data and full uint32 boundaries.
    const extremes = [_]Landmark{ .{ .hash = 0, .frame = 0 }, .{ .hash = std.math.maxInt(u32), .frame = std.math.maxInt(u32) } };
    const tiny = try serialize(allocator, &extremes);
    defer allocator.free(tiny);
    const decoded = try deserialize(allocator, tiny);
    defer allocator.free(decoded);
    try std.testing.expectEqualSlices(Landmark, &extremes, decoded);
}

/// The definition `CompareScratch` must reproduce: every fuzzy pair votes in
/// query order, and each landmark counts once per offset.
fn compareByDefinition(allocator: std.mem.Allocator, query: []const Landmark, reference: []const Landmark) !Match {
    var offsets = std.AutoHashMap(i32, u32).init(allocator);
    defer offsets.deinit();
    var query_votes = std.AutoHashMap(u64, void).init(allocator);
    defer query_votes.deinit();
    var reference_votes = std.AutoHashMap(u64, void).init(allocator);
    defer reference_votes.deinit();
    var q_start: usize = 0;
    while (q_start < query.len) {
        const q_end = CompareScratch.runEnd(query, q_start);
        defer q_start = q_end;
        var storage: [27]u32 = undefined;
        for (neighborHashes(query[q_start].hash, &storage)) |neighbor| {
            const r_start = for (reference, 0..) |landmark, i| {
                if (landmark.hash == neighbor) break i;
            } else continue;
            const r_end = CompareScratch.runEnd(reference, r_start);
            const q_count = @min(q_end - q_start, 16);
            const r_count = @min(r_end - r_start, 16);
            for (0..q_count) |q| for (0..r_count) |r| {
                const qi = q_start + sampledOccurrence(q_end - q_start, q_count, q);
                const ri = r_start + sampledOccurrence(r_end - r_start, r_count, r);
                const bucket: i32 = @intCast(@divFloor(@as(i64, reference[ri].frame) - query[qi].frame, 2));
                const query_key = @as(u64, qi) << 32 | @as(u32, @bitCast(bucket));
                const reference_key = @as(u64, ri) << 32 | @as(u32, @bitCast(bucket));
                if (query_votes.contains(query_key) or reference_votes.contains(reference_key)) continue;
                try query_votes.put(query_key, {});
                try reference_votes.put(reference_key, {});
                const entry = try offsets.getOrPutValue(bucket, 0);
                entry.value_ptr.* += 1;
            };
        }
    }
    var best = Match{};
    var it = offsets.iterator();
    while (it.next()) |entry| {
        const offset = entry.key_ptr.* * 2;
        if (entry.value_ptr.* > best.aligned or (entry.value_ptr.* == best.aligned and offset < best.offset_frames)) {
            best.aligned = entry.value_ptr.*;
            best.offset_frames = offset;
        }
    }
    best.score_ppm = @intCast(@min(1_000_000, @as(u64, best.aligned) * 1_000_000 / @min(query.len, reference.len)));
    return best;
}

test "bounded comparison reproduces the exact alignment definition" {
    const allocator = std.testing.allocator;
    var random = std.Random.DefaultPrng.init(7);
    const rng = random.random();
    for (0..300) |round| {
        // Small hash spaces force repeated hashes, collisions and ties; the
        // edges exercise neighborhoods clipped at 0, 255 and 63.
        const spread: u32 = 1 + rng.uintLessThan(u32, 6);
        const edge = round % 3 == 0;
        var storage: [2][240]Landmark = undefined;
        var sides: [2][]Landmark = undefined;
        for (&storage, &sides) |*landmarks, *side| {
            side.* = landmarks[0 .. 1 + rng.uintLessThan(usize, landmarks.len)];
            for (side.*) |*landmark| {
                const q1 = rng.uintLessThan(u32, spread);
                const q2 = rng.uintLessThan(u32, spread);
                const delta = rng.uintLessThan(u32, spread);
                landmark.* = .{ .hash = if (edge) packHash(255 - q1, 255 - q2, 63 - delta) else packHash(q1, q2, delta), .frame = rng.uintLessThan(u32, 200) };
            }
        }
        // Half the rounds share content at an offset, so a real peak exists.
        if (round % 2 == 0) for (0..@min(sides[0].len, sides[1].len) / 2) |i| {
            sides[1][i] = .{ .hash = sides[0][i].hash, .frame = sides[0][i].frame + 37 };
        };
        for (sides) |side| std.mem.sort(Landmark, side, {}, landmarkLessThan);
        const expected = try compareByDefinition(allocator, sides[0], sides[1]);
        try std.testing.expectEqual(expected, try compare(allocator, sides[0], sides[1]));
        // A floor may only turn matches that miss it into empty ones.
        var scratch = try CompareScratch.init(allocator, sides[0]);
        defer scratch.deinit();
        const floor = MatchFloor{ .aligned = 6, .score_ppm = 120_000 };
        const floored = try scratch.compare(sides[1], floor);
        if (expected.aligned >= floor.aligned and expected.score_ppm >= floor.score_ppm)
            try std.testing.expectEqual(expected, floored)
        else
            try std.testing.expect(floored.aligned < floor.aligned or floored.score_ppm < floor.score_ppm);
    }
}
