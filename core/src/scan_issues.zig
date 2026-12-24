//! Files and folders a scan could not read. A scan skips them, keeps what the
//! catalog already knew about them, and lists them here for the host. The list
//! lives in memory: the next complete scan of a library replaces it.
const std = @import("std");
const sync = @import("sync.zig");

/// Paths kept per library; `total` still counts every skipped entry.
pub const MAX_STORED = 256;

pub const Reason = enum(u32) { permission = 1, busy = 2, unreadable = 3 };

pub const Issue = struct {
    path: []u8,
    is_directory: bool,
    reason: Reason,
};

/// Why `err` concerns one file or folder only, or null when it must stop the
/// scan. Skipping is safe for any single entry because its rows are retained.
pub fn reasonFor(err: anyerror) ?Reason {
    return switch (err) {
        error.AccessDenied, error.PermissionDenied => .permission,
        error.FileBusy, error.DeviceBusy, error.LockViolation, error.SharingViolation, error.WouldBlock => .busy,
        error.InputOutput, error.SymLinkLoop, error.NameTooLong, error.BadPathName => .unreadable,
        else => null,
    };
}

/// The skipped entries of one scan. Only the walk thread adds to it.
pub const Report = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayList(Issue) = .empty,
    total: u32 = 0,

    pub fn deinit(self: *Report) void {
        for (self.items.items) |issue| self.allocator.free(issue.path);
        self.items.deinit(self.allocator);
    }

    pub fn add(self: *Report, relative_path: []const u8, is_directory: bool, reason: Reason) !void {
        self.total +|= 1;
        if (self.items.items.len == MAX_STORED) return;
        const path = try self.allocator.dupe(u8, relative_path);
        errdefer self.allocator.free(path);
        try self.items.append(self.allocator, .{ .path = path, .is_directory = is_directory, .reason = reason });
    }

    /// Drops entries at or below `subtrees`, which a partial scan looked at again.
    fn forget(self: *Report, subtrees: []const []const u8) void {
        var kept: usize = 0;
        for (self.items.items) |issue| {
            if (for (subtrees) |subtree| {
                if (contains(subtree, issue.path)) break true;
            } else false) {
                self.allocator.free(issue.path);
                self.total -|= 1;
            } else {
                self.items.items[kept] = issue;
                kept += 1;
            }
        }
        self.items.shrinkRetainingCapacity(kept);
    }
};

fn contains(directory: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, directory)) return false;
    return path.len == directory.len or path[directory.len] == '/';
}

var mutex: sync.Mutex = .{};
var reports: std.AutoHashMapUnmanaged(i32, Report) = .empty;

/// Records a published scan, taking the entries out of `report`. A complete
/// scan (no `subtrees`) replaces the library's list.
pub fn publish(folder_id: i32, report: *Report, subtrees: []const []const u8) !void {
    mutex.lock();
    defer mutex.unlock();
    const entry = try reports.getOrPut(report.allocator, folder_id);
    if (!entry.found_existing) entry.value_ptr.* = .{ .allocator = report.allocator };
    const stored = entry.value_ptr;
    if (subtrees.len == 0) {
        std.mem.swap(Report, stored, report);
        return;
    }
    stored.forget(subtrees);
    const omitted = report.total - @as(u32, @intCast(report.items.items.len));
    for (report.items.items) |issue| try stored.add(issue.path, issue.is_directory, issue.reason);
    stored.total +|= omitted;
}

pub fn removeFolder(folder_id: i32) void {
    mutex.lock();
    defer mutex.unlock();
    if (reports.fetchRemove(folder_id)) |removed| {
        var report = removed.value;
        report.deinit();
    }
}

/// Catalog-wide changes (closing or restoring) make every list stale.
pub fn clear() void {
    mutex.lock();
    defer mutex.unlock();
    var values = reports.valueIterator();
    while (values.next()) |report| report.deinit();
    reports.clearAndFree(std.heap.c_allocator);
}

/// Calls `body(context, issue, total)` under the lock for the `index`th stored
/// entry. Returns whether it exists.
pub fn read(folder_id: i32, index: usize, context: anytype, comptime body: fn (@TypeOf(context), Issue, u32) void) bool {
    mutex.lock();
    defer mutex.unlock();
    const report = reports.getPtr(folder_id) orelse return false;
    if (index >= report.items.items.len) return false;
    body(context, report.items.items[index], report.total);
    return true;
}

test "a partial scan replaces only the entries it looked at again" {
    const allocator = std.heap.c_allocator;
    defer clear();
    var whole: Report = .{ .allocator = allocator };
    defer whole.deinit();
    try whole.add("reel 1/a.wav", false, .permission);
    try whole.add("reel 10/b.wav", false, .busy);
    try publish(7, &whole, &.{});
    var partial: Report = .{ .allocator = allocator };
    defer partial.deinit();
    try partial.add("reel 1/c.wav", false, .unreadable);
    try publish(7, &partial, &.{"reel 1"});
    const Seen = struct { path: [64]u8 = undefined, len: usize = 0, total: u32 = 0 };
    const copy = struct {
        fn copy(out: *Seen, issue: Issue, total: u32) void {
            @memcpy(out.path[0..issue.path.len], issue.path);
            out.len = issue.path.len;
            out.total = total;
        }
    }.copy;
    var seen: Seen = .{};
    try std.testing.expect(read(7, 0, &seen, copy));
    try std.testing.expectEqualStrings("reel 10/b.wav", seen.path[0..seen.len]);
    try std.testing.expect(read(7, 1, &seen, copy));
    try std.testing.expectEqualStrings("reel 1/c.wav", seen.path[0..seen.len]);
    try std.testing.expectEqual(@as(u32, 2), seen.total);
    try std.testing.expect(!read(7, 2, &seen, copy));
}
