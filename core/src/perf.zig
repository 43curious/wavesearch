const std = @import("std");
const builtin = @import("builtin");
const db = @import("db.zig");
const search = @import("search.zig");
const search_page = @import("search_page.zig");
const types = @import("types.zig");

const RUNS: usize = 30;

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args.deinit();
    _ = args.skip();
    const count = if (args.next()) |raw| try std.fmt.parseInt(usize, raw, 10) else 1_000_000;
    const path = args.next() orelse "../.perf/library.sqlite";
    if (args.next() != null or count == 0) return error.InvalidArguments;

    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    if (std.fs.path.dirname(path)) |directory| std.Io.Dir.cwd().createDirPath(io, directory) catch {};
    std.Io.Dir.cwd().deleteFile(io, path) catch {};
    const wal = try std.fmt.allocPrint(allocator, "{s}-wal", .{path});
    defer allocator.free(wal);
    std.Io.Dir.cwd().deleteFile(io, wal) catch {};
    const shm = try std.fmt.allocPrint(allocator, "{s}-shm", .{path});
    defer allocator.free(shm);
    std.Io.Dir.cwd().deleteFile(io, shm) catch {};

    try db.open(allocator, path);
    defer db.close();
    var clock = std.Io.Clock.awake;
    const index_start = clock.now(io);
    try db.insertSyntheticBenchmarkFiles(count);
    const index_ns = index_start.durationTo(clock.now(io)).toNanoseconds();

    var exact: [RUNS]u64 = undefined;
    var typo: [RUNS]u64 = undefined;
    var folder: [RUNS]u64 = undefined;
    const results = try allocator.alloc(types.WSResult, 100);
    defer allocator.free(results);
    for (0..RUNS) |run| {
        var start = clock.now(io);
        _ = try search.search(allocator, "impact-00000000.wav", null, results.ptr, 1);
        exact[run] = @intCast(start.durationTo(clock.now(io)).toNanoseconds());
        start = clock.now(io);
        _ = try search.search(allocator, "impaxt", null, results.ptr, results.len);
        typo[run] = @intCast(start.durationTo(clock.now(io)).toNanoseconds());
        start = clock.now(io);
        _ = try search.listFolderPage(allocator, @intCast(run % 1000), null, 0, results.ptr, results.len);
        folder[run] = @intCast(start.durationTo(clock.now(io)).toNanoseconds());
    }
    // Pages of a word in every file, and of the whole catalog.
    for ([_][]const u8{ "library", "" }) |text| {
        for (std.enums.values(search_page.Sort)) |sort| {
            for ([_]usize{ 0, count / 2 }) |offset| {
                var pages: [5]u64 = undefined;
                for (&pages) |*elapsed| {
                    const start = clock.now(io);
                    const page = try search_page.page(allocator, text, .{ .sort = sort, .offset = offset, .limit = results.len });
                    elapsed.* = @intCast(start.durationTo(clock.now(io)).toNanoseconds());
                    allocator.free(page.rows);
                }
                std.mem.sort(u64, &pages, {}, std.sort.asc(u64));
                std.debug.print("page_ms query=\"{s}\" sort={t} offset={d} p50={d:.3}\n", .{ text, sort, offset, milliseconds(pages[2]) });
            }
        }
    }
    std.mem.sort(u64, &exact, {}, std.sort.asc(u64));
    std.mem.sort(u64, &typo, {}, std.sort.asc(u64));
    std.mem.sort(u64, &folder, {}, std.sort.asc(u64));
    const stat = try std.Io.Dir.cwd().statFile(io, path, .{});
    const rss = peakRssBytes();
    std.debug.print(
        "corpus={d} schema={d} db_bytes={d} peak_rss_bytes={d} index_s={d:.3}\n" ++
            "exact_ms p50={d:.3} p95={d:.3}\n" ++
            "typo_ms p50={d:.3} p95={d:.3}\n" ++
            "folder_ms p50={d:.3} p95={d:.3}\n",
        .{
            count,
            db.SCHEMA_VERSION,
            stat.size,
            rss,
            seconds(index_ns),
            milliseconds(percentile(&exact, 50)),
            milliseconds(percentile(&exact, 95)),
            milliseconds(percentile(&typo, 50)),
            milliseconds(percentile(&typo, 95)),
            milliseconds(percentile(&folder, 50)),
            milliseconds(percentile(&folder, 95)),
        },
    );
    if (count >= 1_000_000 and (milliseconds(percentile(&exact, 95)) > 100 or milliseconds(percentile(&typo, 95)) > 250 or milliseconds(percentile(&folder, 95)) > 100 or rss > 512 * 1024 * 1024))
        return error.PerformanceBudgetExceeded;
}

pub fn percentile(values: []const u64, percent: usize) u64 {
    return values[@min(values.len - 1, (values.len * percent + 99) / 100 - 1)];
}

pub fn milliseconds(ns: anytype) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000.0;
}

fn seconds(ns: anytype) f64 {
    return @as(f64, @floatFromInt(ns)) / 1_000_000_000.0;
}

const WinProcessMemoryCounters = extern struct {
    cb: u32,
    page_fault_count: u32,
    peak_working_set_size: usize,
    working_set_size: usize,
    quota_peak_paged_pool_usage: usize,
    quota_paged_pool_usage: usize,
    quota_peak_non_paged_pool_usage: usize,
    quota_non_paged_pool_usage: usize,
    pagefile_usage: usize,
    peak_pagefile_usage: usize,
};

extern "kernel32" fn GetCurrentProcess() callconv(.winapi) *anyopaque;
extern "kernel32" fn K32GetProcessMemoryInfo(process: *anyopaque, counters: *WinProcessMemoryCounters, cb: u32) callconv(.winapi) i32;

pub fn peakRssBytes() u64 {
    if (builtin.os.tag == .windows) {
        var counters = std.mem.zeroes(WinProcessMemoryCounters);
        counters.cb = @sizeOf(WinProcessMemoryCounters);
        if (K32GetProcessMemoryInfo(GetCurrentProcess(), &counters, counters.cb) == 0) return 0;
        return @intCast(counters.peak_working_set_size);
    }
    // Zig's libc binding avoids translated anonymous unions in glibc rusage.
    var usage: std.c.rusage = undefined;
    if (std.c.getrusage(std.c.rusage.SELF, &usage) != 0) return 0;
    const raw: u64 = @intCast(@max(usage.maxrss, 0));
    return if (builtin.os.tag == .macos) raw else raw * 1024;
}
