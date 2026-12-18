const std = @import("std");

pub const waveform: u32 = 1;
pub const acoustic: u32 = 2;
pub const semantic: u32 = 4;
const slots = [_]u32{ waveform, acoustic, waveform, semantic };

pub const BALANCED_IDLE_SECONDS: f64 = 30.0;

pub const Mode = enum(u32) {
    fast_only = 0,
    balanced = 1,
    complete = 2,
};

pub const Blocker = enum(u32) {
    none = 0,
    fast_only = 1,
    user_paused = 2,
    metadata_scan = 3,
    search = 4,
    playback = 5,
    selected_analysis = 6,
    thermal_pressure = 7,
    memory_pressure = 8,
    low_power_mode = 9,
    battery_power = 10,
    waiting_for_idle = 11,
    no_available_libraries = 12,
};

pub const Flag = struct {
    pub const user_paused: u32 = 1 << 0;
    pub const metadata_scanning: u32 = 1 << 1;
    pub const searching: u32 = 1 << 2;
    pub const playing: u32 = 1 << 3;
    pub const selected_analysis: u32 = 1 << 4;
    pub const thermal_constrained: u32 = 1 << 5;
    pub const memory_constrained: u32 = 1 << 6;
    pub const low_power_mode: u32 = 1 << 7;
    pub const on_battery: u32 = 1 << 8;
    pub const has_available_library: u32 = 1 << 9;
};

pub const PolicyInput = struct {
    mode: Mode,
    flags: u32,
    idle_seconds: f64,
};

pub const PolicyDecision = struct {
    blocker: Blocker,
    idle_seconds_remaining: u32 = 0,
};

/// Shared admission policy for macOS, Linux, and Windows frontends.
/// Hosts report OS facts (power, idle, thermal, memory, foreground activity);
/// the core decides whether background refinement may start or continue.
pub fn evaluatePolicy(input: PolicyInput) PolicyDecision {
    if (input.mode == .fast_only) return .{ .blocker = .fast_only };
    if (input.flags & Flag.user_paused != 0) return .{ .blocker = .user_paused };
    if (input.flags & Flag.metadata_scanning != 0) return .{ .blocker = .metadata_scan };
    if (input.flags & Flag.searching != 0) return .{ .blocker = .search };
    if (input.flags & Flag.playing != 0) return .{ .blocker = .playback };
    if (input.flags & Flag.selected_analysis != 0) return .{ .blocker = .selected_analysis };
    if (input.flags & Flag.thermal_constrained != 0) return .{ .blocker = .thermal_pressure };
    if (input.flags & Flag.memory_constrained != 0) return .{ .blocker = .memory_pressure };
    if (input.flags & Flag.has_available_library == 0) return .{ .blocker = .no_available_libraries };
    if (input.mode != .balanced) return .{ .blocker = .none };
    if (input.flags & Flag.low_power_mode != 0) return .{ .blocker = .low_power_mode };
    if (input.flags & Flag.on_battery != 0) return .{ .blocker = .battery_power };
    const idle = if (std.math.isFinite(input.idle_seconds)) input.idle_seconds else 0.0;
    if (idle < BALANCED_IDLE_SECONDS) {
        const remaining = @ceil(BALANCED_IDLE_SECONDS - idle);
        const clamped: u32 = if (remaining < 1.0) 1 else if (remaining > @as(f64, @floatFromInt(std.math.maxInt(u32)))) std.math.maxInt(u32) else @intFromFloat(remaining);
        return .{ .blocker = .waiting_for_idle, .idle_seconds_remaining = clamped };
    }
    return .{ .blocker = .none };
}

/// Bounded 20-sample sliding-window throughput estimator per refinement queue.
/// Requires at least 3 valid completed steps before reporting an estimate.
pub const Estimator = struct {
    const WINDOW: usize = 20;
    const MIN_SAMPLES: usize = 3;

    const Sample = struct { items: i64 = 0, seconds: f64 = 0 };
    const QueueWindow = struct {
        samples: [WINDOW]Sample = @splat(.{}),
        count: usize = 0,
        next: usize = 0,
    };

    queues: [3]QueueWindow = @splat(.{}),

    fn queueIndex(queue: u32) ?usize {
        return switch (queue) {
            waveform => 0,
            acoustic => 1,
            semantic => 2,
            else => null,
        };
    }

    pub fn record(self: *Estimator, queue: u32, items: i64, seconds: f64) void {
        if (items <= 0 or !std.math.isFinite(seconds) or !(seconds > 0)) return;
        const idx = queueIndex(queue) orelse return;
        var win = &self.queues[idx];
        win.samples[win.next] = .{ .items = items, .seconds = seconds };
        win.next = (win.next + 1) % WINDOW;
        if (win.count < WINDOW) win.count += 1;
    }

    pub fn secondsPerItem(self: *const Estimator, queue: u32) ?f64 {
        const idx = queueIndex(queue) orelse return null;
        const win = &self.queues[idx];
        if (win.count < MIN_SAMPLES) return null;
        var total_items: f64 = 0;
        var total_seconds: f64 = 0;
        for (win.samples[0..win.count]) |s| {
            total_items += @floatFromInt(s.items);
            total_seconds += s.seconds;
        }
        if (!(total_items > 0) or !std.math.isFinite(total_seconds)) return null;
        return total_seconds / total_items;
    }
};

/// Shared fair queue scheduler with per-queue backoff/deferral deadlines.
/// Callers pass monotonic millisecond timestamps so scheduling is deterministic
/// and independent of wall-clock jumps across macOS, Linux, and Windows.
pub const Scheduler = struct {
    cursor: u32 = 0,
    deferred_until_ms: [3]i64 = .{ 0, 0, 0 },

    pub fn deferredMask(self: *const Scheduler, now_ms: i64) u32 {
        var mask: u32 = 0;
        if (now_ms < self.deferred_until_ms[0]) mask |= waveform;
        if (now_ms < self.deferred_until_ms[1]) mask |= acoustic;
        if (now_ms < self.deferred_until_ms[2]) mask |= semantic;
        return mask;
    }

    pub fn nextQueue(self: *Scheduler, ready_mask: u32, now_ms: i64) u32 {
        const eligible = ready_mask & ~self.deferredMask(now_ms);
        return next(&self.cursor, eligible);
    }

    pub fn deferQueue(self: *Scheduler, queue: u32, until_ms: i64) void {
        const idx = Estimator.queueIndex(queue) orelse return;
        if (until_ms > self.deferred_until_ms[idx]) self.deferred_until_ms[idx] = until_ms;
    }

    pub fn resetDeferrals(self: *Scheduler, queue_mask: u32) void {
        const mask = if (queue_mask == 0) (waveform | acoustic | semantic) else queue_mask;
        if (mask & waveform != 0) self.deferred_until_ms[0] = 0;
        if (mask & acoustic != 0) self.deferred_until_ms[1] = 0;
        if (mask & semantic != 0) self.deferred_until_ms[2] = 0;
    }
};

/// Select one admitted step, skipping unavailable queues without losing fairness.
/// A continuously ready queue is selected within four completed selections.
pub fn next(cursor: *u32, ready_mask: u32) u32 {
    for (slots) |_| {
        const index = cursor.* % slots.len;
        cursor.* = @intCast((index + 1) % slots.len);
        const queue = slots[index];
        if (ready_mask & queue != 0) return queue;
    }
    return 0;
}

test "ready refinement queues make bounded progress with a persistent backlog" {
    for (0..8) |ready| {
        var cursor: u32 = 0;
        var previous: [3]?usize = @splat(null);
        var counts: [3]usize = @splat(0);
        for (0..100) |step| {
            const selected = next(&cursor, @intCast(ready));
            if (ready == 0) {
                try std.testing.expectEqual(@as(u32, 0), selected);
                continue;
            }
            try std.testing.expect(selected & ready != 0);
            const index: usize = @intCast(@ctz(selected));
            if (previous[index]) |last| {
                try std.testing.expect(step - last <= slots.len);
            } else {
                try std.testing.expect(step < slots.len);
            }
            previous[index] = step;
            counts[index] += 1;
            for (0..3) |i| {
                if (ready & (@as(usize, 1) << @intCast(i)) != 0 and step >= slots.len) {
                    try std.testing.expect(step - (previous[i] orelse 0) < slots.len);
                }
            }
        }
        if (ready == 7) try std.testing.expectEqualSlices(usize, &.{ 50, 25, 25 }, &counts);
    }
    // A parked queue can resume without resetting the cursor or waiting for
    // another queue's backlog to finish.
    var cursor: u32 = 0;
    _ = next(&cursor, waveform);
    try std.testing.expectEqual(acoustic, next(&cursor, waveform | acoustic));
    _ = next(&cursor, waveform | acoustic);
    try std.testing.expectEqual(semantic, next(&cursor, waveform | acoustic | semantic));
}

test "portable refinement policy enforces mode, foreground, pressure, power and idle rules" {
    const base_flags = Flag.has_available_library;
    try std.testing.expectEqual(Blocker.fast_only, evaluatePolicy(.{ .mode = .fast_only, .flags = base_flags, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.user_paused, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.user_paused, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.metadata_scan, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.metadata_scanning, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.search, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.searching, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.playback, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.playing, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.selected_analysis, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.selected_analysis, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.thermal_pressure, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.thermal_constrained, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.memory_pressure, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.memory_constrained, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.no_available_libraries, evaluatePolicy(.{ .mode = .complete, .flags = 0, .idle_seconds = 60 }).blocker);

    // Complete mode ignores battery, low power mode, and idle time.
    try std.testing.expectEqual(Blocker.none, evaluatePolicy(.{ .mode = .complete, .flags = base_flags | Flag.on_battery | Flag.low_power_mode, .idle_seconds = 0 }).blocker);

    // Balanced mode enforces low power, battery, and 30s idle countdown.
    try std.testing.expectEqual(Blocker.low_power_mode, evaluatePolicy(.{ .mode = .balanced, .flags = base_flags | Flag.low_power_mode, .idle_seconds = 60 }).blocker);
    try std.testing.expectEqual(Blocker.battery_power, evaluatePolicy(.{ .mode = .balanced, .flags = base_flags | Flag.on_battery, .idle_seconds = 60 }).blocker);
    const waiting = evaluatePolicy(.{ .mode = .balanced, .flags = base_flags, .idle_seconds = 12.1 });
    try std.testing.expectEqual(Blocker.waiting_for_idle, waiting.blocker);
    try std.testing.expectEqual(@as(u32, 18), waiting.idle_seconds_remaining);
    try std.testing.expectEqual(Blocker.none, evaluatePolicy(.{ .mode = .balanced, .flags = base_flags, .idle_seconds = 30.0 }).blocker);
}

test "refinement estimator learns after 3 valid samples and slides over 20-step window" {
    var est = Estimator{};
    est.record(waveform, 0, 1.0);
    est.record(waveform, 1, 0.0);
    est.record(waveform, 1, std.math.nan(f64));
    try std.testing.expect(est.secondsPerItem(waveform) == null);
    est.record(waveform, 1, 2.0);
    est.record(waveform, 1, 4.0);
    try std.testing.expect(est.secondsPerItem(waveform) == null);
    est.record(waveform, 2, 6.0);
    try std.testing.expectApproxEqAbs(@as(f64, 3.0), est.secondsPerItem(waveform).?, 1e-9);
    try std.testing.expect(est.secondsPerItem(acoustic) == null);
    // Sliding past 20 samples evicts older slow samples.
    for (0..20) |_| est.record(waveform, 1, 0.5);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), est.secondsPerItem(waveform).?, 1e-9);
}

test "refinement scheduler respects per-queue deferral deadlines and resets" {
    var sched = Scheduler{};
    const all = waveform | acoustic | semantic;
    try std.testing.expectEqual(@as(u32, 0), sched.deferredMask(1000));
    try std.testing.expectEqual(waveform, sched.nextQueue(all, 1000));

    sched.deferQueue(acoustic, 5000);
    try std.testing.expectEqual(acoustic, sched.deferredMask(2000));
    try std.testing.expectEqual(waveform, sched.nextQueue(all, 2000));
    try std.testing.expectEqual(semantic, sched.nextQueue(all, 2000));

    // Once now_ms reaches the deadline, acoustic becomes eligible again.
    try std.testing.expectEqual(@as(u32, 0), sched.deferredMask(5000));
    try std.testing.expectEqual(waveform, sched.nextQueue(all, 5000));
    try std.testing.expectEqual(acoustic, sched.nextQueue(all, 5000));

    // Explicit reset clears deferred queues immediately.
    sched.deferQueue(waveform, 9000);
    sched.deferQueue(semantic, 9000);
    try std.testing.expectEqual(waveform | semantic, sched.deferredMask(6000));
    sched.resetDeferrals(waveform);
    try std.testing.expectEqual(semantic, sched.deferredMask(6000));
    sched.resetDeferrals(0);
    try std.testing.expectEqual(@as(u32, 0), sched.deferredMask(6000));
}
