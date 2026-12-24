//! Tags and collections shared by everyone who uses one library folder.
//!
//! The library holds `.wavesearch/tags`, where each member writes only its own
//! JSON file, so a plain file server needs no locks. A file lists the member's
//! own changes; the newest change to a tag wins. The catalog keeps the merged
//! entries and which ones this member's files carried after the last sync,
//! which tells a tag removed here from one that has not arrived yet.
const std = @import("std");
const db = @import("db.zig");
const selects = @import("selects.zig");
const decomposition = @import("unicode_decomposition.zig").table;
const c = db.c;

pub const FOLDER = ".wavesearch/tags";
const MAX_FILE = 16 * 1024 * 1024;
const MAX_ENTRIES = 100_000;
const MAX_MEMBERS = 256;
/// The largest integer every JSON reader keeps exact.
const MAX_TIME = 1 << 53;

pub const schema =
    "CREATE TABLE IF NOT EXISTS shared_libraries(folder_id INTEGER PRIMARY KEY,member TEXT NOT NULL CHECK(length(member)=32),dirty INTEGER NOT NULL DEFAULT 1 CHECK(dirty IN(0,1)));" ++
    "CREATE TABLE IF NOT EXISTS shared_entries(folder_id INTEGER NOT NULL REFERENCES shared_libraries(folder_id) ON DELETE CASCADE,path TEXT NOT NULL,kind INTEGER NOT NULL CHECK(kind IN(1,2)),name TEXT NOT NULL,start_ms INTEGER NOT NULL,end_ms INTEGER NOT NULL,changed_ms INTEGER NOT NULL,present INTEGER NOT NULL CHECK(present IN(0,1)),mine INTEGER NOT NULL CHECK(mine IN(0,1)),applied INTEGER NOT NULL CHECK(applied IN(0,1)),PRIMARY KEY(folder_id,path,kind,name,start_ms,end_ms)) WITHOUT ROWID;";
pub const dropForTests = "DROP TABLE shared_entries; DROP TABLE shared_libraries;";
pub const contract = "SELECT l.member,l.dirty,e.path,e.kind,e.name,e.start_ms,e.end_ms,e.changed_ms,e.present,e.mine,e.applied FROM shared_libraries l JOIN shared_entries e ON e.folder_id=l.folder_id LIMIT 0";

pub const Report = struct {
    /// Other members' files.
    members: u32 = 0,
    /// Files that could not be read; what they said earlier still counts.
    skipped: u32 = 0,
    /// Tags and collections changed in this catalog.
    received: u32 = 0,
    /// Local changes offered to the others.
    sent: u32 = 0,
};

const Key = struct {
    /// Relative to the library with `/`, canonically decomposed.
    path: []const u8,
    kind: selects.Kind,
    name: []const u8,
    start_ms: i64,
    end_ms: i64,

    const Context = struct {
        pub fn hash(_: Context, key: Key) u64 {
            var hasher = std.hash.Wyhash.init(0);
            std.hash.autoHashStrat(&hasher, key, .Deep);
            return hasher.final();
        }
        pub fn eql(_: Context, a: Key, b: Key) bool {
            return a.kind == b.kind and a.start_ms == b.start_ms and a.end_ms == b.end_ms and std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.path, b.path);
        }
    };
};

const Entry = struct {
    changed_ms: i64,
    present: bool,
    mine: bool,
    applied: bool = false,
    touched: bool = true,
};
const Entries = std.HashMapUnmanaged(Key, Entry, Key.Context, 80);

const Line = struct { path: []const u8, kind: u32, name: []const u8, start_ms: i64 = -1, end_ms: i64 = -1, changed_ms: i64, present: bool };
const Document = struct { version: u32, entries: []const Line };

/// Reads what the others wrote, applies it, and writes this member's changes.
pub fn sync(gpa: std.mem.Allocator, io: std.Io, folder_id: i32, root: []const u8, now_ms: i64) !Report {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const member = try memberID(arena, folder_id);
    // An unplugged library must not become an empty folder.
    var library = try std.Io.Dir.openDirAbsolute(io, root, .{});
    defer library.close(io);
    try library.createDirPath(io, FOLDER);
    var folder = try library.openDir(io, FOLDER, .{ .iterate = true });
    defer folder.close(io);

    var report: Report = .{};
    var read = try readMembers(arena, io, folder, member, &report);
    const publish = try merge(arena, folder_id, now_ms, &read, &report);
    if (publish) |bytes| {
        const own = try std.fmt.allocPrint(arena, "{s}.json", .{member});
        const partial = try std.fmt.allocPrint(arena, "{s}.partial", .{member});
        try folder.writeFile(io, .{ .sub_path = partial, .data = bytes });
        try folder.rename(partial, folder, own, io);
        db.lock();
        defer db.mutex.unlock();
        const clean = try db.prepareLocked("UPDATE shared_libraries SET dirty=0 WHERE folder_id=? AND member=?");
        defer _ = c.sqlite3_finalize(clean);
        try db.bindInt(clean, 1, folder_id);
        try db.bindText(clean, 2, member);
        try finish(clean);
    }
    return report;
}

/// Removing a library ends its membership; the shared files stay.
pub fn forgetLocked(folder_id: i32) !void {
    const stmt = try db.prepareLocked("DELETE FROM shared_libraries WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, folder_id);
    try finish(stmt);
}

fn memberID(arena: std.mem.Allocator, folder_id: i32) ![]const u8 {
    db.lock();
    defer db.mutex.unlock();
    const insert = try db.prepareLocked("INSERT OR IGNORE INTO shared_libraries(folder_id,member) VALUES(?,lower(hex(randomblob(16))))");
    defer _ = c.sqlite3_finalize(insert);
    try db.bindInt(insert, 1, folder_id);
    try finish(insert);
    const stmt = try db.prepareLocked("SELECT member FROM shared_libraries WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, folder_id);
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.SharedTagsReadFailed;
    return arena.dupe(u8, db.columnSlice(stmt, 0));
}

const Members = struct {
    lines: std.ArrayList(struct { line: Line, own: bool }) = .empty,
    own_exists: bool = false,
};

fn readMembers(arena: std.mem.Allocator, io: std.Io, folder: std.Io.Dir, member: []const u8, report: *Report) !Members {
    var result: Members = .{};
    var names: std.ArrayList([]const u8) = .empty;
    var iterator = folder.iterate();
    while (try iterator.next(io)) |item| {
        // Hidden names include macOS's `._` companions on file servers.
        if (item.name[0] == '.' or !std.mem.endsWith(u8, item.name, ".json")) continue;
        if (names.items.len == MAX_MEMBERS) return error.SharedTagsLimit;
        try names.append(arena, try arena.dupe(u8, item.name));
    }
    for (names.items) |name| {
        const own = std.mem.eql(u8, name[0 .. name.len - ".json".len], member);
        if (own) result.own_exists = true else report.members += 1;
        const bytes = folder.readFileAlloc(io, name, arena, .limited(MAX_FILE + 1)) catch {
            report.skipped += 1;
            continue;
        };
        const document = parse(arena, bytes) catch |err| switch (err) {
            error.OutOfMemory, error.UnsupportedSharedTags => return err,
            else => {
                report.skipped += 1;
                continue;
            },
        };
        for (document.entries) |line| try result.lines.append(arena, .{ .line = line, .own = own });
        if (result.lines.items.len > MAX_ENTRIES * 4) return error.SharedTagsLimit;
    }
    return result;
}

fn parse(arena: std.mem.Allocator, bytes: []const u8) !Document {
    const document = std.json.parseFromSliceLeaky(Document, arena, bytes, .{ .ignore_unknown_fields = true, .max_value_len = 4096 }) catch |err| {
        // A later version may have changed what an entry looks like.
        const version = std.json.parseFromSliceLeaky(struct { version: u32 }, arena, bytes, .{ .ignore_unknown_fields = true }) catch return err;
        return if (version.version > 1) error.UnsupportedSharedTags else err;
    };
    if (document.version != 1) return error.UnsupportedSharedTags;
    if (document.entries.len > MAX_ENTRIES) return error.SharedTagsLimit;
    for (document.entries) |line| {
        try selects.validatePath(line.path);
        try selects.validateName(line.name);
        try selects.validateRange(line.start_ms, line.end_ms);
        if (line.kind != 1 and line.kind != 2) return error.InvalidSharedTags;
        if (line.kind == 1 and line.start_ms != -1) return error.InvalidSharedTags;
        if (line.changed_ms < 0 or line.changed_ms > MAX_TIME) return error.InvalidSharedTags;
    }
    return document;
}

/// Returns this member's new file when it has to be written.
fn merge(arena: std.mem.Allocator, folder_id: i32, now_ms: i64, read: *Members, report: *Report) !?[]const u8 {
    db.lock();
    defer db.mutex.unlock();
    try db.execLocked("BEGIN IMMEDIATE;");
    errdefer db.execLocked("ROLLBACK;") catch {};
    const catalog = selects.Catalog{ .handle = try db.handleLocked() };
    var entries = try load(arena, folder_id);
    var dirty = !read.own_exists or try isDirty(folder_id);
    var newest = std.math.clamp(now_ms, 0, MAX_TIME);

    for (read.lines.items) |item| {
        const line = item.line;
        const slot = try entries.getOrPut(arena, .{ .path = try canonical(arena, line.path), .kind = @fromBackingInt(@intCast(line.kind)), .name = line.name, .start_ms = line.start_ms, .end_ms = line.end_ms });
        if (slot.found_existing) {
            const known = slot.value_ptr.*;
            // Members settle a tie the same way: keep the tag.
            if (line.changed_ms < known.changed_ms or (line.changed_ms == known.changed_ms and line.present == known.present)) continue;
            if (line.changed_ms == known.changed_ms and known.present) continue;
        }
        slot.value_ptr.* = .{ .changed_ms = line.changed_ms, .present = line.present, .mine = item.own, .applied = slot.found_existing and slot.value_ptr.applied };
    }
    var all = entries.iterator();
    // Later than everything seen, whatever this computer's clock says.
    while (all.next()) |item| newest = @max(newest, @min(item.value_ptr.changed_ms + 1, MAX_TIME));

    var local: std.HashMapUnmanaged(Key, i32, Key.Context, 80) = .empty;
    try loadLocal(arena, folder_id, &local);
    var here = local.iterator();
    while (here.next()) |item| {
        const slot = try entries.getOrPut(arena, item.key_ptr.*);
        const known: ?Entry = if (slot.found_existing) slot.value_ptr.* else null;
        if (known != null and known.?.present) {
            if (!known.?.applied) {
                slot.value_ptr.applied = true;
                slot.value_ptr.touched = true;
            }
        } else if (known != null and known.?.applied) {
            try change(arena, catalog, item.value_ptr.*, item.key_ptr.*, false);
            slot.value_ptr.applied = false;
            slot.value_ptr.touched = true;
            report.received += 1;
        } else {
            slot.value_ptr.* = .{ .changed_ms = newest, .present = true, .mine = true, .applied = true };
            dirty = true;
            report.sent += 1;
        }
    }
    var files: Files = .{ .folder_id = folder_id };
    all = entries.iterator();
    while (all.next()) |item| {
        if (!item.value_ptr.present or local.contains(item.key_ptr.*)) continue;
        const file_id = try files.find(arena, item.key_ptr.path);
        if (file_id == null) {
            // Not a removal: the file moved, or its library is still being read.
            if (item.value_ptr.applied) item.value_ptr.touched = true;
            item.value_ptr.applied = false;
        } else if (item.value_ptr.applied) {
            item.value_ptr.* = .{ .changed_ms = newest, .present = false, .mine = true };
            dirty = true;
            report.sent += 1;
        } else {
            try change(arena, catalog, file_id.?, item.key_ptr.*, true);
            item.value_ptr.applied = true;
            item.value_ptr.touched = true;
            report.received += 1;
        }
    }
    if (entries.count() > MAX_ENTRIES) return error.SharedTagsLimit;
    if (report.received > 0) try catalog.validateCapacity();
    try store(folder_id, &entries);
    const own = if (dirty) try ownFile(arena, &entries) else null;
    const state = try db.prepareLocked("UPDATE shared_libraries SET dirty=? WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(state);
    try db.bindInt(state, 1, @intFromBool(dirty));
    try db.bindInt(state, 2, folder_id);
    try finish(state);
    try db.execLocked("COMMIT;");
    return own;
}

fn change(arena: std.mem.Allocator, catalog: selects.Catalog, file_id: i32, key: Key, enabled: bool) !void {
    const source = try catalog.boundSource(arena, file_id);
    const id = source.id orelse if (enabled) try catalog.insert(arena, source) else return;
    try catalog.membership(id, key.kind, key.name, key.start_ms, key.end_ms, enabled);
}

fn isDirty(folder_id: i32) !bool {
    const stmt = try db.prepareLocked("SELECT dirty FROM shared_libraries WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, folder_id);
    // The library was removed while its folder was being read.
    if (c.sqlite3_step(stmt) != c.SQLITE_ROW) return error.ConcurrentCatalogChange;
    return c.sqlite3_column_int(stmt, 0) != 0;
}

fn load(arena: std.mem.Allocator, folder_id: i32) !Entries {
    var entries: Entries = .empty;
    const stmt = try db.prepareLocked("SELECT path,kind,name,start_ms,end_ms,changed_ms,present,mine,applied FROM shared_entries WHERE folder_id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, folder_id);
    while (try row(stmt)) try entries.put(arena, .{
        .path = try arena.dupe(u8, db.columnSlice(stmt, 0)),
        .kind = @fromBackingInt(@intCast(c.sqlite3_column_int(stmt, 1))),
        .name = try arena.dupe(u8, db.columnSlice(stmt, 2)),
        .start_ms = c.sqlite3_column_int64(stmt, 3),
        .end_ms = c.sqlite3_column_int64(stmt, 4),
    }, .{
        .changed_ms = c.sqlite3_column_int64(stmt, 5),
        .present = c.sqlite3_column_int(stmt, 6) != 0,
        .mine = c.sqlite3_column_int(stmt, 7) != 0,
        .applied = c.sqlite3_column_int(stmt, 8) != 0,
        .touched = false,
    });
    return entries;
}

fn store(folder_id: i32, entries: *Entries) !void {
    const stmt = try db.prepareLocked("INSERT OR REPLACE INTO shared_entries(folder_id,path,kind,name,start_ms,end_ms,changed_ms,present,mine,applied) VALUES(?,?,?,?,?,?,?,?,?,?)");
    defer _ = c.sqlite3_finalize(stmt);
    var all = entries.iterator();
    while (all.next()) |item| {
        const key = item.key_ptr.*;
        const entry = item.value_ptr.*;
        if (!entry.touched) continue;
        _ = c.sqlite3_reset(stmt);
        try db.bindInt(stmt, 1, folder_id);
        try db.bindText(stmt, 2, key.path);
        try db.bindInt64(stmt, 3, @backingInt(key.kind));
        try db.bindText(stmt, 4, key.name);
        for ([_]i64{ key.start_ms, key.end_ms, entry.changed_ms, @intFromBool(entry.present), @intFromBool(entry.mine), @intFromBool(entry.applied) }, 5..) |value, i| try db.bindInt64(stmt, @intCast(i), value);
        try finish(stmt);
    }
}

fn loadLocal(arena: std.mem.Allocator, folder_id: i32, local: anytype) !void {
    const stmt = try db.prepareLocked("SELECT f.relative_path,f.id,1,t.name,-1,-1 FROM user_sources s JOIN files f ON f.id=s.file_id JOIN user_tags t ON t.source_id=s.id WHERE f.folder_id=?1 " ++
        "UNION ALL SELECT f.relative_path,f.id,2,m.name,m.start_ms,m.end_ms FROM user_sources s JOIN files f ON f.id=s.file_id JOIN user_collections m ON m.source_id=s.id WHERE f.folder_id=?1");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, folder_id);
    while (try row(stmt)) try local.put(arena, .{
        .path = try canonical(arena, try arena.dupe(u8, db.columnSlice(stmt, 0))),
        .kind = @fromBackingInt(@intCast(c.sqlite3_column_int(stmt, 2))),
        .name = try arena.dupe(u8, db.columnSlice(stmt, 3)),
        .start_ms = c.sqlite3_column_int64(stmt, 4),
        .end_ms = c.sqlite3_column_int64(stmt, 5),
    }, c.sqlite3_column_int(stmt, 1));
}

/// Finds files by canonical path. Only accented names need more than the index.
const Files = struct {
    folder_id: i32,
    accented: ?std.StringHashMapUnmanaged(i32) = null,

    fn find(self: *Files, arena: std.mem.Allocator, path: []const u8) !?i32 {
        const exact = try db.prepareLocked("SELECT id FROM files WHERE folder_id=? AND relative_path=?");
        defer _ = c.sqlite3_finalize(exact);
        try db.bindInt(exact, 1, self.folder_id);
        try db.bindText(exact, 2, path);
        if (try row(exact)) return c.sqlite3_column_int(exact, 0);
        if (isAscii(path)) return null;
        if (self.accented == null) {
            self.accented = .empty;
            const stmt = try db.prepareLocked("SELECT relative_path,id FROM files WHERE folder_id=? AND length(relative_path)!=length(CAST(relative_path AS BLOB))");
            defer _ = c.sqlite3_finalize(stmt);
            try db.bindInt(stmt, 1, self.folder_id);
            while (try row(stmt)) try self.accented.?.put(arena, try canonical(arena, try arena.dupe(u8, db.columnSlice(stmt, 0))), c.sqlite3_column_int(stmt, 1));
        }
        return self.accented.?.get(path);
    }
};

fn ownFile(arena: std.mem.Allocator, entries: *Entries) ![]const u8 {
    var lines: std.ArrayList(Line) = .empty;
    var all = entries.iterator();
    while (all.next()) |item| if (item.value_ptr.mine) {
        const key = item.key_ptr.*;
        try lines.append(arena, .{ .path = key.path, .kind = @backingInt(key.kind), .name = key.name, .start_ms = key.start_ms, .end_ms = key.end_ms, .changed_ms = item.value_ptr.changed_ms, .present = item.value_ptr.present });
    };
    const bytes = try std.json.Stringify.valueAlloc(arena, Document{ .version = 1, .entries = lines.items }, .{});
    if (bytes.len > MAX_FILE) return error.SharedTagsLimit;
    return bytes;
}

fn row(stmt: *c.sqlite3_stmt) !bool {
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_ROW => true,
        c.SQLITE_DONE => false,
        else => error.SharedTagsReadFailed,
    };
}

fn finish(stmt: *c.sqlite3_stmt) !void {
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return error.SharedTagsWriteFailed;
}

fn isAscii(text: []const u8) bool {
    for (text) |byte| if (byte >= 0x80) return false;
    return true;
}

/// Canonical decomposition, so a name means the same file whether a system
/// stores its accents composed or not. ASCII paths return unchanged.
fn canonical(arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (isAscii(path)) return path;
    var out: std.ArrayList(u8) = .empty;
    var view = (try std.unicode.Utf8View.init(path)).iterator();
    while (view.nextCodepoint()) |scalar| try decompose(arena, &out, scalar);
    return out.items;
}

fn decompose(arena: std.mem.Allocator, out: *std.ArrayList(u8), scalar: u21) !void {
    if (scalar >= 0xAC00 and scalar <= 0xD7A3) {
        const index = scalar - 0xAC00;
        try append(arena, out, 0x1100 + index / 588);
        try append(arena, out, 0x1161 + index % 588 / 28);
        if (index % 28 != 0) try append(arena, out, 0x11A7 + index % 28);
        return;
    }
    var low: usize = 0;
    var high: usize = decomposition.len;
    while (low < high) {
        const middle = (low + high) / 2;
        const mapping = decomposition[middle];
        if (mapping[0] == scalar) {
            try decompose(arena, out, mapping[1]);
            return append(arena, out, mapping[2]);
        }
        if (mapping[0] < scalar) low = middle + 1 else high = middle;
    }
    return append(arena, out, scalar);
}

fn append(arena: std.mem.Allocator, out: *std.ArrayList(u8), scalar: u21) !void {
    var encoded: [4]u8 = undefined;
    try out.appendSlice(arena, encoded[0..try std.unicode.utf8Encode(scalar, &encoded)]);
}

test "composed and decomposed names are one path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "a/caf\u{e9}.wav", "a/cafe\u{301}.wav" },
        .{ "\u{1ec7}", "e\u{323}\u{302}" },
        .{ "\u{304c}\u{d55c}", "\u{304b}\u{3099}\u{1112}\u{1161}\u{11ab}" },
    }) |pair| for (pair) |form| try std.testing.expectEqualStrings(pair[1], try canonical(arena.allocator(), form));
}
