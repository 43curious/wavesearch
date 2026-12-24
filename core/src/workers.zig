//! Bounded parallelism: one call works through its items on a few threads and
//! joins them before returning, so draining stays exact.
const std = @import("std");
const builtin = @import("builtin");

/// Refining more files at once than this gains little: inference becomes limited by
/// memory bandwidth, and each file in flight needs tens of MiB.
pub const MAX_WORKERS: usize = 4;

/// Threads for `items` independent items: at most half of the CPU's.
pub fn count(items: usize) usize {
    const cpus = std.Thread.getCpuCount() catch 2;
    return @max(1, @min(items, MAX_WORKERS, cpus / 2));
}

/// Calls `step(context, index)` once for every index below `items`, on up to
/// `threads` threads including the caller's. After an error no new item
/// starts; the first error is returned once every thread has finished.
pub fn forEach(threads: usize, items: usize, context: anytype, comptime step: fn (@TypeOf(context), usize) anyerror!void) !void {
    const Shared = struct {
        context: @TypeOf(context),
        items: usize,
        next: std.atomic.Value(usize) = .init(0),
        failure: std.atomic.Value(u16) = .init(0),
        qos: Qos,

        fn loop(self: *@This()) void {
            while (self.failure.load(.acquire) == 0) {
                const index = self.next.fetchAdd(1, .acq_rel);
                if (index >= self.items) return;
                step(self.context, index) catch |err| {
                    _ = self.failure.cmpxchgStrong(0, @intFromError(err), .acq_rel, .acquire);
                };
            }
        }

        fn thread(self: *@This()) void {
            self.qos.apply();
            self.loop();
        }
    };
    var shared = Shared{ .context = context, .items = items, .qos = Qos.current() };
    var spawned: [MAX_WORKERS - 1]std.Thread = undefined;
    var spawned_count: usize = 0;
    while (spawned_count < spawned.len and spawned_count + 1 < @min(threads, items)) : (spawned_count += 1) {
        // Fewer threads only make the call slower.
        spawned[spawned_count] = std.Thread.spawn(.{}, Shared.thread, .{&shared}) catch break;
    }
    shared.loop();
    for (spawned[0..spawned_count]) |thread| thread.join();
    const failure = shared.failure.load(.acquire);
    if (failure != 0) return @errorFromInt(failure);
}

/// New macOS threads do not inherit the caller's quality of service, which
/// would run background refinement at foreground priority.
const Qos = if (builtin.os.tag.isDarwin()) struct {
    class: c_uint,

    extern "c" fn qos_class_self() c_uint;
    extern "c" fn pthread_set_qos_class_self_np(class: c_uint, relative_priority: c_int) c_int;

    fn current() Qos {
        return .{ .class = qos_class_self() };
    }

    fn apply(self: Qos) void {
        _ = pthread_set_qos_class_self_np(self.class, 0);
    }
} else struct {
    fn current() Qos {
        return .{};
    }

    fn apply(_: Qos) void {}
};

test "every item runs once and the first error stops new items" {
    const Context = struct {
        ran: [100]std.atomic.Value(u32) = @splat(.init(0)),
        fail_at: usize = std.math.maxInt(usize),

        fn step(self: *@This(), index: usize) anyerror!void {
            _ = self.ran[index].fetchAdd(1, .monotonic);
            if (index == self.fail_at) return error.ExpectedFailure;
        }
    };
    var complete = Context{};
    try forEach(MAX_WORKERS, complete.ran.len, &complete, Context.step);
    for (&complete.ran) |*ran| try std.testing.expectEqual(1, ran.load(.monotonic));

    var failing = Context{ .fail_at = 0 };
    try std.testing.expectError(error.ExpectedFailure, forEach(1, failing.ran.len, &failing, Context.step));
    try std.testing.expectEqual(0, failing.ran[1].load(.monotonic));
    try forEach(MAX_WORKERS, 0, &failing, Context.step);
}
