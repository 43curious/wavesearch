//! Every match of a search, in the caller's order, a page at a time.
//!
//! Relevance starts with the ranked list that `search.zig` builds from its
//! bounded candidate stages. The other full-text matches follow by BM25. Any
//! other order covers the same set of files.
const std = @import("std");
const db = @import("db.zig");
const search = @import("search.zig");
const selects = @import("selects.zig");
const vector = @import("vector.zig");
const query_cancel = @import("query.zig");
const c = db.c;

pub const Sort = enum(u32) { relevance, name, duration, date, sample_rate };
/// What the query text selects: a search, or the name of a saved list.
pub const Scope = enum(u32) { search, favourites, tag, collection };

pub const Request = struct {
    scope: Scope = .search,
    folder_id: ?i32 = null,
    sort: Sort = .relevance,
    descending: bool = false,
    offset: usize = 0,
    limit: usize,
    embedding: ?[]const f32 = null,
};

pub const Page = struct {
    rows: []db.Candidate,
    /// Every match, not only this page.
    total: usize,
    /// No file has the query's words: these are its closest matches.
    approximate: bool,
};

pub const schema = "CREATE INDEX IF NOT EXISTS idx_files_mtime ON files(mtime_ns);" ++
    "CREATE INDEX IF NOT EXISTS idx_audio_metadata_sample_rate ON file_audio_metadata(sample_rate);";
pub const dropForTests = "DROP INDEX idx_files_mtime; DROP INDEX idx_audio_metadata_sample_rate;";

/// File IDs seen so far. IDs are dense, so a bit each stays small.
const IdSet = struct {
    bits: std.DynamicBitSetUnmanaged = .{},
    count: usize = 0,

    fn add(self: *IdSet, allocator: std.mem.Allocator, id: i32) !bool {
        const index: usize = @intCast(id);
        if (index >= self.bits.bit_length) try self.bits.resize(allocator, @max(index + 1, self.bits.bit_length * 2, 4096), false);
        if (self.bits.isSet(index)) return false;
        self.bits.set(index);
        self.count += 1;
        return true;
    }

    fn remove(self: *IdSet, id: i32) bool {
        const index: usize = @intCast(id);
        if (index >= self.bits.bit_length or !self.bits.isSet(index)) return false;
        self.bits.unset(index);
        return true;
    }
};

const Hit = struct {
    id: i32,
    /// Matches of the words themselves come before those of their synonyms.
    synonym: bool,
    rank: f64,

    fn less(_: void, a: Hit, b: Hit) bool {
        if (a.synonym != b.synonym) return b.synonym;
        if (a.rank != b.rank) return a.rank < b.rank;
        return a.id < b.id;
    }
};

pub fn page(allocator: std.mem.Allocator, text: []const u8, request: Request) !Page {
    try query_cancel.check();
    var matches: IdSet = .{};
    defer matches.bits.deinit(allocator);

    if (request.scope != .search) {
        try collectSaved(allocator, text, request, &matches);
        return finish(allocator, try ordered(allocator, &matches, request), matches.count, false);
    }
    const parsed = search.parseSearchQuery(text);
    if (parsed.impossible) return .{ .rows = &.{}, .total = 0, .approximate = false };
    const filter = parsed.toFilter(request.folder_id);
    if (parsed.text.isEmpty()) {
        try collectFiltered(allocator, filter, &matches);
        return finish(allocator, try ordered(allocator, &matches, request), matches.count, false);
    }

    const ranked = try search.rankedRows(allocator, text, request.embedding, request.folder_id);
    defer allocator.free(ranked);
    var hits: std.ArrayList(Hit) = .empty;
    defer hits.deinit(allocator);
    // Reading BM25 for every match is only needed beyond the ranked list.
    const beyond = request.sort == .relevance and request.offset + request.limit > ranked.len;
    for (0..parsed.alternativeCount()) |index| {
        const words = parsed.alternative(index);
        const literal = search.buildLiteralQuery(words);
        if (literal.isEmpty()) continue;
        try collectText(allocator, literal.slice(), filter, false, if (beyond) &hits else null, &matches);
        const expanded = search.buildQuery(words);
        if (!std.mem.eql(u8, expanded.slice(), literal.slice()))
            try collectText(allocator, expanded.slice(), filter, true, if (beyond) &hits else null, &matches);
    }
    const approximate = matches.count == 0 and ranked.len > 0;
    for (ranked) |*row| _ = try matches.add(allocator, row.file_id);
    const total = matches.count;
    if (request.sort != .relevance) return finish(allocator, try ordered(allocator, &matches, request), total, approximate);

    if (!beyond) {
        return .{ .rows = try allocator.dupe(db.Candidate, ranked[request.offset..][0..request.limit]), .total = total, .approximate = approximate };
    }
    for (ranked) |*row| _ = matches.remove(row.file_id);
    std.mem.sort(Hit, hits.items, {}, Hit.less);
    var ids: std.ArrayList(i32) = .empty;
    errdefer ids.deinit(allocator);
    var position = ranked.len;
    for (hits.items) |hit| {
        if (!matches.bits.isSet(@intCast(hit.id))) continue;
        if (position >= request.offset + request.limit) break;
        if (position >= request.offset) try ids.append(allocator, hit.id);
        position += 1;
    }
    const tail = try finish(allocator, try ids.toOwnedSlice(allocator), total, approximate);
    if (request.offset >= ranked.len) return tail;
    defer allocator.free(tail.rows);
    return .{ .rows = try std.mem.concat(allocator, db.Candidate, &.{ ranked[request.offset..], tail.rows }), .total = total, .approximate = approximate };
}

/// Reads the rows of `ids`, which it frees.
fn finish(allocator: std.mem.Allocator, ids: []i32, total: usize, approximate: bool) !Page {
    defer allocator.free(ids);
    const reader = try db.LexicalReader.acquire();
    defer reader.release();
    const rows = try db.candidatesForIds(allocator, reader.handle, ids);
    return .{ .rows = rows, .total = total, .approximate = approximate };
}

fn nextId(stmt: *c.sqlite3_stmt) !?i32 {
    try query_cancel.check();
    return switch (c.sqlite3_step(stmt)) {
        c.SQLITE_DONE => null,
        c.SQLITE_ROW => std.math.cast(i32, c.sqlite3_column_int64(stmt, 0)) orelse error.ResultIdOverflow,
        else => error.StepFailed,
    };
}

fn collectText(allocator: std.mem.Allocator, match: []const u8, filter: vector.Filter, synonym: bool, hits: ?*std.ArrayList(Hit), matches: *IdSet) !void {
    const reader = try db.LexicalReader.acquire();
    defer reader.release();
    var predicate_buf: [1024]u8 = undefined;
    const predicate = try db.ftsFilterPredicate(&predicate_buf, filter);
    var sql_buf: [1536]u8 = undefined;
    const sql = try std.mem.printSentinel(&sql_buf, "SELECT rowid{s} FROM files_fts WHERE files_fts MATCH :q{s}", .{ if (hits != null) ",rank" else "", predicate }, 0);
    const stmt = try db.prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindNamedText(stmt, ":q", match);
    try db.bindFilterNamed(stmt, filter);
    var check = try db.TextCheck.init(reader.handle, filter.text);
    defer check.deinit();
    while (try nextId(stmt)) |id| {
        if (!try check.accepts(id)) continue;
        if (!try matches.add(allocator, id)) continue;
        if (hits) |list| try list.append(allocator, .{ .id = id, .synonym = synonym, .rank = c.sqlite3_column_double(stmt, 1) });
    }
}

fn collectFiltered(allocator: std.mem.Allocator, filter: vector.Filter, matches: *IdSet) !void {
    const reader = try db.LexicalReader.acquire();
    defer reader.release();
    var predicate_buf: [1024]u8 = undefined;
    const predicate = if (filter.hasSqlFilter()) try db.fileFilterPredicate(&predicate_buf, filter) else "1";
    var sql_buf: [1536]u8 = undefined;
    const stmt = try db.prepareOn(reader.handle, try std.mem.printSentinel(&sql_buf, "SELECT id FROM files WHERE {s}", .{predicate}, 0));
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindFilterNamed(stmt, filter);
    var check = try db.TextCheck.init(reader.handle, filter.text);
    defer check.deinit();
    while (try nextId(stmt)) |id| {
        if (try check.accepts(id)) _ = try matches.add(allocator, id);
    }
}

fn collectSaved(allocator: std.mem.Allocator, name: []const u8, request: Request, matches: *IdSet) !void {
    const reader = try db.LexicalReader.acquire();
    defer reader.release();
    const stmt = try db.prepareOn(reader.handle, switch (request.scope) {
        .search => unreachable,
        .favourites => "SELECT f.id FROM user_sources s JOIN files f ON f.id=s.file_id WHERE s.favourite=1 AND (:folder IS NULL OR f.folder_id=:folder)",
        .tag => "SELECT f.id FROM user_tags t JOIN user_sources s ON s.id=t.source_id JOIN files f ON f.id=s.file_id WHERE t.name=:name AND (:folder IS NULL OR f.folder_id=:folder)",
        .collection => "SELECT f.id FROM user_collections t JOIN user_sources s ON s.id=t.source_id JOIN files f ON f.id=s.file_id WHERE t.name=:name AND (:folder IS NULL OR f.folder_id=:folder)",
    });
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindNamedText(stmt, ":name", name);
    try db.bindFilterNamed(stmt, .{ .folder_id = request.folder_id });
    while (try nextId(stmt)) |id| _ = try matches.add(allocator, id);
}

/// One page of `matches` in catalog order, walking the index of the sorted
/// column. Files without a known value come last in both directions.
fn ordered(allocator: std.mem.Allocator, matches: *IdSet, request: Request) ![]i32 {
    var ids: std.ArrayList(i32) = .empty;
    errdefer ids.deinit(allocator);
    if (request.offset >= matches.count) return ids.toOwnedSlice(allocator);
    const reader = try db.LexicalReader.acquire();
    defer reader.release();
    const sql = switch (request.sort) {
        inline else => |sort| if (request.descending) orderSql(sort, " DESC") else orderSql(sort, ""),
    };
    const stmt = try db.prepareOn(reader.handle, sql);
    defer _ = c.sqlite3_finalize(stmt);
    var position: usize = 0;
    while (ids.items.len < request.limit) {
        const id = try nextId(stmt) orelse break;
        if (!matches.remove(id)) continue;
        if (position >= request.offset) try ids.append(allocator, id);
        position += 1;
    }
    var unknown = matches.bits.iterator(.{});
    while (ids.items.len < request.limit) {
        const id = unknown.next() orelse break;
        if (position >= request.offset) try ids.append(allocator, @intCast(id));
        position += 1;
    }
    return ids.toOwnedSlice(allocator);
}

fn orderSql(comptime sort: Sort, comptime direction: []const u8) [*:0]const u8 {
    return switch (sort) {
        .relevance, .name => "SELECT id FROM files ORDER BY name COLLATE NOCASE" ++ direction ++ ",id" ++ direction,
        .duration => "SELECT id FROM files WHERE duration_ms>0 ORDER BY duration_ms" ++ direction ++ ",id" ++ direction,
        .date => "SELECT id FROM files WHERE mtime_ns>=0 ORDER BY mtime_ns" ++ direction ++ ",id" ++ direction,
        .sample_rate => "SELECT file_id FROM file_audio_metadata WHERE sample_rate>0 ORDER BY sample_rate" ++ direction ++ ",file_id" ++ direction,
    };
}
