const std = @import("std");
const db = @import("db.zig");
const types = @import("types.zig");
const compressed_metadata = @import("compressed_metadata.zig");
const ucs = @import("ucs.zig");
const wav_metadata = @import("wav_metadata.zig");
const clap_audio = @import("clap_audio.zig");
const audio_file = @import("audio_file.zig");
const semantic = @import("semantic.zig");
const vector = @import("vector.zig");
const ranking = @import("ranking.zig");
const query_cancel = @import("query.zig");
const text_mod = @import("text.zig");
const isDelimiter = text_mod.isDelimiter;
const normalizeText = text_mod.normalize;
const DirHandle = if (@import("builtin").os.tag == .windows) *anyopaque else c_int;
extern fn ws_directory_identity(descriptor: DirHandle, identity: *[2]u64) c_int;

const AUDIO_EXTENSIONS = [_][]const u8{ ".wav", ".w64", ".aiff", ".aif", ".aifc", ".mp3", ".flac", ".ogg", ".m4a" };
pub const MAX_QUERY_LEN = 1024;
const MAX_CANDIDATES = 256;

pub const IndexOptions = struct {
    deep: bool = false,
    fast: bool = false,
    cancel: ?*const std.atomic.Value(bool) = null,
    discovered: ?*std.atomic.Value(u64) = null,
    /// Relative directories to rescan; empty walks the whole root. Files
    /// elsewhere keep their indexed rows, as if a full walk found them
    /// unchanged. Validate with `normalizeSubtrees`.
    subtrees: []const []const u8 = &.{},
};

/// Sorts relative directories and drops those nested in another. Rejects
/// empty, absolute, `.`/`..` and empty components so a subtree cannot name
/// anything outside its root.
pub fn normalizeSubtrees(allocator: std.mem.Allocator, input: []const []const u8) ![][]const u8 {
    for (input) |subtree| {
        if (subtree.len == 0 or subtree[0] == '/' or subtree[subtree.len - 1] == '/') return error.InvalidSubtree;
        var parts = std.mem.splitScalar(u8, subtree, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..") or std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidSubtree;
        }
    }
    const sorted = try allocator.dupe([]const u8, input);
    defer allocator.free(sorted);
    std.mem.sort([]const u8, sorted, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    var kept: std.ArrayList([]const u8) = .empty;
    errdefer kept.deinit(allocator);
    // Sorting puts a parent before its descendants, so each kept entry
    // only needs checking against those already kept.
    next: for (sorted) |subtree| {
        for (kept.items) |parent| {
            if (std.mem.eql(u8, parent, subtree)) continue :next;
            if (std.mem.startsWith(u8, subtree, parent) and subtree[parent.len] == '/') continue :next;
        }
        try kept.append(allocator, subtree);
    }
    return kept.toOwnedSlice(allocator);
}

pub fn indexFolder(allocator: std.mem.Allocator, folder_id: i32, path: []const u8) !void {
    return indexFolderWithOptions(allocator, folder_id, path, .{});
}

pub fn indexFolderWithOptions(allocator: std.mem.Allocator, folder_id: i32, path: []const u8, options: IndexOptions) !void {
    if (options.deep and options.fast) return error.InvalidIndexMode;
    // The expensive and failure-prone filesystem/audio scan happens before the
    // write transaction. WAL readers see an atomic old-or-new catalog throughout
    // publication, without waiting for the indexing connection's transaction.
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var stage = try db.IndexStage.initForSubtrees(folder_id, options.subtrees, options.cancel);
    defer stage.deinit();

    var dir = try std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true });
    defer dir.close(io);
    var root_identity: [2]u64 = undefined;
    if (ws_directory_identity(dir.handle, &root_identity) != 0) return error.FileChangedDuringScan;
    var buffers: ScanBuffers = .{};
    defer buffers.deinit(allocator);
    // A new library has nothing to retain, so it is always walked whole.
    if (options.subtrees.len == 0 or !stage.folder_has_rows) {
        try walkDirectory(allocator, io, &stage, dir, path, "", options, &buffers);
    } else {
        for (options.subtrees) |subtree| {
            // A removed subtree is walked as empty, so its files are missing.
            var sub = openSubtree(io, dir, subtree) catch |err| switch (err) {
                error.FileNotFound, error.NotDir => continue,
                else => return err,
            };
            defer sub.close(io);
            try walkDirectory(allocator, io, &stage, sub, path, subtree, options, &buffers);
        }
    }

    // Stage's primary-key traversal gives deterministic fresh IDs without a
    // second manifest, duplicated strings, publication array or in-memory sort.
    if (options.cancel) |token| if (token.load(.acquire)) return error.Cancelled;
    var root_check = std.Io.Dir.openDirAbsolute(io, path, .{}) catch return error.FileChangedDuringScan;
    defer root_check.close(io);
    var root_after: [2]u64 = undefined;
    if (ws_directory_identity(root_check.handle, &root_after) != 0 or !std.meta.eql(root_after, root_identity)) return error.FileChangedDuringScan;
    try stage.publishAtRoot(path, options.cancel);
}

const ScanBuffers = struct {
    full_path: std.ArrayList(u8) = .empty,
    relative: std.ArrayList(u8) = .empty,
    text: std.ArrayList(u8) = .empty,
    description: std.ArrayList(u8) = .empty,
    prefix: std.ArrayList(u8) = .empty,

    fn deinit(self: *ScanBuffers, allocator: std.mem.Allocator) void {
        inline for (.{ &self.full_path, &self.relative, &self.text, &self.description, &self.prefix }) |list| list.deinit(allocator);
    }
};

/// Opens a validated relative directory one component at a time. Each
/// component must be listed with exactly these bytes as a real directory:
/// insensitive filesystems would otherwise open a differently spelled name,
/// and staged paths must match indexed ones byte for byte. Symbolic links
/// are not followed, as in a full walk. Mismatches report FileNotFound.
fn openSubtree(io: std.Io, root: std.Io.Dir, subtree: []const u8) !std.Io.Dir {
    var current = root;
    var owned = false;
    errdefer if (owned) current.close(io);
    var parts = std.mem.splitScalar(u8, subtree, '/');
    while (parts.next()) |part| {
        var listing = try current.openDir(io, ".", .{ .iterate = true });
        defer listing.close(io);
        var entries = listing.iterate();
        const listed = while (try entries.next(io)) |entry| {
            if (std.mem.eql(u8, entry.name, part)) break entry.kind == .directory;
        } else false;
        if (!listed) return error.FileNotFound;
        const next = try current.openDir(io, part, .{ .iterate = true, .follow_symlinks = false });
        if (owned) current.close(io);
        current = next;
        owned = true;
    }
    return current;
}

/// Stages every audio file below `dir`, whose path relative to the library
/// root is `subtree` ("" for the root itself).
fn walkDirectory(allocator: std.mem.Allocator, io: std.Io, stage: *db.IndexStage, dir: std.Io.Dir, path: []const u8, subtree: []const u8, options: IndexOptions, buffers: *ScanBuffers) !void {
    var walker = try dir.walk(allocator);
    defer walker.deinit();
    const full_path = &buffers.full_path;
    const text = &buffers.text;
    const description = &buffers.description;
    const prefix = &buffers.prefix;
    const relative = &buffers.relative;

    while (true) {
        if (options.cancel) |token| if (token.load(.acquire)) return error.Cancelled;
        // An incomplete walk must not become an authoritative snapshot: doing
        // so would delete previously indexed files from an inaccessible subtree.
        const entry = (try walker.next(io)) orelse break;
        if (entry.kind != .file or !isAudioFile(entry.basename)) continue;

        relative.clearRetainingCapacity();
        if (subtree.len != 0) {
            try relative.appendSlice(allocator, subtree);
            try relative.append(allocator, '/');
        }
        try relative.appendSlice(allocator, entry.path);
        if (@import("builtin").os.tag == .windows) {
            for (relative.items) |*ch| if (ch.* == '\\') {
                ch.* = '/';
            };
        }
        const relative_path = relative.items;
        full_path.clearRetainingCapacity();
        try full_path.appendSlice(allocator, path);
        if (!std.mem.endsWith(u8, path, "/") and !std.mem.endsWith(u8, path, "\\")) try full_path.append(allocator, std.fs.path.sep);
        const rel_start = full_path.items.len;
        try full_path.appendSlice(allocator, relative_path);
        if (@import("builtin").os.tag == .windows) {
            for (full_path.items[rel_start..]) |*ch| if (ch.* == '/') {
                ch.* = '\\';
            };
        }

        const pre_stat = if (!options.deep) blk: {
            const st = try entry.dir.statFile(io, entry.basename, .{});
            const pre_size: i64 = @intCast(@min(st.size, @as(u64, std.math.maxInt(i64))));
            const pre_mtime: i64 = @intCast(st.mtime.nanoseconds);
            if (options.discovered) |counter| _ = counter.fetchAdd(1, .monotonic);
            if (try stage.retainIfUnchanged(relative_path, pre_size, pre_mtime)) continue;
            break :blk st;
        } else null;

        var file = try std.Io.Dir.openFileAbsolute(io, full_path.items, .{});
        defer file.close(io);
        const stat = try file.stat(io);
        const file_size: i64 = @intCast(@min(stat.size, @as(u64, std.math.maxInt(i64))));
        const mtime_ns: i64 = @intCast(stat.mtime.nanoseconds);
        if (pre_stat == null) {
            if (options.discovered) |counter| _ = counter.fetchAdd(1, .monotonic);
        } else if (stat.inode != pre_stat.?.inode or stat.size != pre_stat.?.size or stat.mtime.nanoseconds != pre_stat.?.mtime.nanoseconds) {
            return error.FileChangedDuringScan;
        }

        text.clearRetainingCapacity();
        try appendNormalizedPathText(allocator, text, relative_path);
        const extension = std.fs.path.extension(relative_path);
        const wav = std.ascii.eqlIgnoreCase(extension, ".wav") or std.ascii.eqlIgnoreCase(extension, ".w64");
        const prefix_limit: u64 = FAST_HASH_BLOCK_SIZE;
        try prefix.resize(allocator, @intCast(@min(stat.size, prefix_limit)));
        if (try file.readPositionalAll(io, prefix.items, 0) != prefix.items.len) return error.FileChangedDuringScan;
        if (audio_file.bytes_read) |counter| counter.* += prefix.items.len;
        const reader = audio_file.Reader{ .handle = &file, .io = io, .size = stat.size, .prefix = prefix.items, .cancel = options.cancel };
        description.clearRetainingCapacity();
        var metadata = wav_metadata.Technical{};
        var embedded_ucs: ?u32 = null;
        const compressed_format: compressed_metadata.Format = if (std.ascii.eqlIgnoreCase(std.fs.path.extension(relative_path), ".mp3")) .mp3 else .sniff;
        if (wav) {
            metadata.limited = wav_metadata.readWithCategory(allocator, text, description, &embedded_ucs, reader, if (options.fast) wav_metadata.FAST_BUDGET else wav_metadata.NORMAL_BUDGET, options.cancel) catch |err| switch (err) {
                error.TruncatedMetadata, error.MalformedMetadata => true,
                else => return err,
            };
        } else {
            metadata.limited = compressed_metadata.readWithCategory(allocator, text, description, &embedded_ucs, reader, compressed_format, if (options.fast) wav_metadata.FAST_BUDGET else wav_metadata.NORMAL_BUDGET) catch |err| switch (err) {
                error.TruncatedMetadata, error.MalformedMetadata => true,
                else => return err,
            };
        }
        const resolved_ucs = ucs.fromFilename(entry.basename) orelse embedded_ucs;
        if (resolved_ucs) |index| {
            const category = ucs.entries[index];
            try wav_metadata.clean(allocator, text, category.category);
            try wav_metadata.clean(allocator, text, category.subcategory);
            try wav_metadata.clean(allocator, description, category.category);
            try wav_metadata.clean(allocator, description, category.subcategory);
        }
        var duration_ms: i32 = 0;
        if (clap_audio.isBuiltInAudioPath(full_path.items)) {
            if (clap_audio.headerInfo(reader)) |info| {
                duration_ms = info.duration_ms;
                metadata.channels = info.channels;
                metadata.sample_rate = info.sample_rate;
                metadata.bit_depth = info.bit_depth;
                metadata.encoding = info.encoding;
            } else |err| {
                if (err == error.Cancelled) return err;
                if (err == error.MetadataReadLimit) metadata.limited = true;
            }
        } else if (compressed_metadata.headerInfo(reader, compressed_format) catch |err| switch (err) {
            error.Cancelled => return err,
            else => null,
        }) |info| {
            duration_ms = info.duration_ms;
            metadata.channels = info.channels;
            metadata.sample_rate = info.sample_rate;
            metadata.bit_depth = info.bit_depth;
            metadata.encoding = info.encoding;
        }
        var identity = try file_identity.compute(reader, if (options.deep) .deep else if (options.fast) .fast else .normal, file_size, mtime_ns, options.cancel);
        if (identity.sha256 == null and try stage.hasMoveCandidate(relative_path, file_size)) {
            const complete = try file_identity.compute(reader, .deep, file_size, mtime_ns, options.cancel);
            identity.sha256 = complete.sha256;
        }
        // Reusing a descriptor must not hide a file replaced at its path
        // while we inspected it, even if its size and mtime were preserved.
        const current = std.Io.Dir.cwd().statFile(io, full_path.items, .{}) catch return error.FileChangedDuringScan;
        if (current.inode != stat.inode or current.size != stat.size or
            current.mtime.nanoseconds != stat.mtime.nanoseconds or
            current.ctime.nanoseconds != stat.ctime.nanoseconds) return error.FileChangedDuringScan;

        try stage.append(.{
            .path = full_path.items,
            .relative_path = relative_path,
            .name = entry.basename,
            .search_text = text.items,
            .description = description.items,
            .metadata = metadata,
            .ucs_id = resolved_ucs,
            .duration_ms = duration_ms,
            .content_hash = identity.value,
            .identity_kind = identity.kind,
            .hash_algorithm = identity.algorithm,
            .sha256 = identity.sha256,
            .file_size = file_size,
            .mtime_ns = mtime_ns,
        });
    }
}

pub const QueryBuf = text_mod.QueryBuf;

pub fn buildQuery(input: []const u8) QueryBuf {
    return buildFtsQuery(input, true);
}

fn buildFtsQuery(input: []const u8, expand_synonyms: bool) QueryBuf {
    var q = QueryBuf{};
    var token: [96]u8 = undefined;
    var token_len: usize = 0;
    var prev: u8 = 0;
    for (input) |raw| {
        const ch = std.ascii.toLower(raw);
        const camel_boundary = token_len > 0 and std.ascii.isUpper(raw) and std.ascii.isLower(prev);
        if (isDelimiter(ch) or camel_boundary) {
            appendQueryToken(&q, token[0..token_len], expand_synonyms);
            token_len = 0;
        }
        if (!isDelimiter(ch) and token_len < token.len) {
            token[token_len] = ch;
            token_len += 1;
        }
        prev = raw;
    }
    appendQueryToken(&q, token[0..token_len], expand_synonyms);
    return q;
}

fn appendQueryToken(q: *QueryBuf, token: []const u8, expand_synonyms: bool) void {
    if (token.len == 0) return;
    const syns = if (expand_synonyms) @import("sound_vocabulary.zig").equivalents(token) else &.{};
    var needed: usize = token.len + 3; // quoted token plus '*'
    if (syns.len > 0) {
        needed += 2; // parentheses
        for (syns) |syn| {
            if (!std.mem.eql(u8, token, syn)) needed += 4 + syn.len + 3;
        }
    }
    if (q.len > 0) needed += 5; // " AND "
    // Never leave a syntactically incomplete FTS expression at the fixed cap.
    if (needed > q.buf.len - q.len) {
        // Keep the literal term when its group cannot fit the expansion cap.
        const literal_needed = token.len + 3 + @as(usize, if (q.len > 0) 5 else 0);
        if (literal_needed <= q.buf.len - q.len) {
            if (q.len > 0) appendSlice(q, " AND ");
            appendQuotedPrefix(q, token);
        }
        return;
    }

    if (q.len > 0) appendSlice(q, " AND ");
    if (syns.len == 0) {
        appendQuotedPrefix(q, token);
        return;
    }
    appendByte(q, '(');
    appendQuotedPrefix(q, token);
    for (syns) |syn| {
        if (std.mem.eql(u8, token, syn)) continue;
        appendSlice(q, " OR ");
        appendQuotedPrefix(q, syn);
    }
    appendByte(q, ')');
}

fn appendQuotedPrefix(q: *QueryBuf, token: []const u8) void {
    appendByte(q, '"');
    for (token) |b| {
        if (b == '"') appendByte(q, '"');
        appendByte(q, b);
    }
    appendSlice(q, "\"*");
}

fn appendByte(q: *QueryBuf, b: u8) void {
    if (q.len < q.buf.len) {
        q.buf[q.len] = b;
        q.len += 1;
    }
}
fn appendSlice(q: *QueryBuf, s: []const u8) void {
    for (s) |b| appendByte(q, b);
}

pub const ParsedQuery = struct {
    text: QueryBuf,
    excluded: QueryBuf = .{},
    min_ms: i32 = 0,
    max_ms: i32 = 0,
    impossible: bool = false,
    category: ?u32 = null,
    channels: ?u32 = null,
    sample_rate: ?u32 = null,
    bit_depth: ?u32 = null,
    format_ext: ?[]const u8 = null,
    /// `tag:` names a result must all carry, lowercased between 0x1f
    /// separators (`\x1fa\x1fb\x1f`) so SQL can test each with `instr`.
    tags: QueryBuf = .{},
    tag_count: u32 = 0,
    /// Offsets in `text` where each `OR` alternative after the first begins.
    alternative_starts: [MAX_ALTERNATIVES - 1]u16 = undefined,
    alternative_breaks: usize = 0,
    /// `"phrase"`, `name:` and `path:` constraints, as normalized text ranges
    /// in `required_text`. Their words also join `text` for retrieval.
    required_text: QueryBuf = .{},
    requirements: [MAX_REQUIREMENTS]Requirement = undefined,
    requirement_count: usize = 0,

    pub const Field = enum { text, name, path };
    pub const Requirement = struct { field: Field, start: u16, len: u16 };

    fn require(self: *ParsedQuery, field: Field, raw: []const u8) void {
        const norm = normalizeText(raw);
        if (norm.len == 0 or self.requirement_count == MAX_REQUIREMENTS) return;
        if (self.required_text.len + norm.len > self.required_text.buf.len) return;
        const start = self.required_text.len;
        appendSlice(&self.required_text, norm.slice());
        self.requirements[self.requirement_count] = .{ .field = field, .start = @intCast(start), .len = @intCast(norm.len) };
        self.requirement_count += 1;
    }

    pub fn alternativeCount(self: *const ParsedQuery) usize {
        return self.alternative_breaks + 1;
    }

    /// The words of one `OR` alternative; the whole text when there is no `OR`.
    pub fn alternative(self: *const ParsedQuery, index: usize) []const u8 {
        const text = self.text.slice();
        const start = if (index == 0) 0 else self.alternative_starts[index - 1];
        const end = if (index == self.alternative_breaks) text.len else self.alternative_starts[index];
        return std.mem.trim(u8, text[start..end], " ");
    }

    /// Best lexical tier for `row` across `OR` alternatives.
    fn classifyBest(self: *const ParsedQuery, row: *const db.Candidate, allow_fts: bool) ?u8 {
        var best: ?u8 = null;
        for (0..self.alternativeCount()) |index| {
            const normalized = normalizeText(self.alternative(index));
            if (classify(normalized.slice(), row, allow_fts)) |tier| best = @min(best orelse tier, tier);
        }
        return best;
    }

    fn exactInAnyAlternative(self: *const ParsedQuery, row: *const db.Candidate) bool {
        for (0..self.alternativeCount()) |index| {
            if (isExactMatch(normalizeText(self.alternative(index)).slice(), row)) return true;
        }
        return false;
    }

    fn appendText(self: *ParsedQuery, value: []const u8, after_or: *bool) void {
        if (after_or.* and self.text.len > 0 and self.alternative_breaks < MAX_ALTERNATIVES - 1) {
            self.alternative_starts[self.alternative_breaks] = @intCast(self.text.len);
            self.alternative_breaks += 1;
        }
        after_or.* = false;
        if (self.text.len > 0) appendByte(&self.text, ' ');
        appendSlice(&self.text, value);
    }

    fn requireTag(self: *ParsedQuery, raw: []const u8) void {
        const name = std.mem.trim(u8, raw, " ");
        if (name.len == 0 or name.len > 128 or std.mem.indexOfScalar(u8, name, TAG_SEPARATOR) != null) {
            self.impossible = true;
            return;
        }
        var key_buf: [130]u8 = undefined;
        key_buf[0] = TAG_SEPARATOR;
        for (name, key_buf[1..][0..name.len]) |ch, *out| out.* = std.ascii.toLower(ch);
        key_buf[name.len + 1] = TAG_SEPARATOR;
        const key = key_buf[0 .. name.len + 2];
        if (std.mem.indexOf(u8, self.tags.slice(), key) != null) return;
        // Consecutive keys share their separator.
        const appended = if (self.tags.len == 0) key else key[1..];
        if (appended.len > self.tags.buf.len - self.tags.len) {
            self.impossible = true;
            return;
        }
        appendSlice(&self.tags, appended);
        self.tag_count += 1;
    }

    fn requirementText(self: *const ParsedQuery, requirement: Requirement) []const u8 {
        return self.required_text.buf[requirement.start..][0..requirement.len];
    }

    /// Whether lexical/semantic candidates need a per-row text check.
    fn checksRows(self: *const ParsedQuery) bool {
        return self.excluded.len > 0 or self.requirement_count > 0;
    }

    /// A row fails if it contains an excluded term or misses a requirement.
    fn rejects(self: *const ParsedQuery, row: *const db.Candidate) bool {
        if (!self.checksRows()) return false;
        if (matchesExcluded(self.excluded.slice(), row)) return true;
        if (self.requirement_count == 0) return false;
        const name = normalizeText(zSlice(&row.name));
        const text = normalizeText(zSlice(&row.search_text));
        const path = normalizeText(zSlice(&row.path));
        for (self.requirements[0..self.requirement_count]) |requirement| {
            const wanted = self.requirementText(requirement);
            const found = switch (requirement.field) {
                .text => containsPhrase(name.slice(), wanted) or containsPhrase(text.slice(), wanted),
                .name => containsPhrase(name.slice(), wanted),
                .path => containsPhrase(path.slice(), wanted),
            };
            if (!found) return true;
        }
        return false;
    }

    /// The filter borrows `tags` from this query, which must outlive it.
    pub fn toFilter(self: *const ParsedQuery, folder_id: ?i32) vector.Filter {
        return .{
            .folder_id = folder_id,
            .min_duration_ms = self.min_ms,
            .max_duration_ms = self.max_ms,
            .category = self.category,
            .channels = self.channels,
            .sample_rate = self.sample_rate,
            .bit_depth = self.bit_depth,
            .format_ext = self.format_ext,
            .tags = if (self.tag_count > 0) self.tags.slice() else null,
            .tag_count = self.tag_count,
        };
    }

    pub fn hasFilter(self: ParsedQuery) bool {
        return self.category != null or self.min_ms != 0 or self.max_ms != 0 or self.channels != null or self.sample_rate != null or self.bit_depth != null or self.format_ext != null or self.tag_count > 0;
    }
};

const MAX_REQUIREMENTS = 8;
/// `a OR b` alternatives each run the lexical stages; later `OR`s join the last.
const MAX_ALTERNATIVES = 4;
const TAG_SEPARATOR: u8 = 0x1f;

/// Splits on whitespace, except inside double quotes, so `"metal door"` and
/// `name:"metal door"` stay single parts.
const QueryParts = struct {
    query: []const u8,
    index: usize = 0,

    fn next(self: *QueryParts) ?[]const u8 {
        while (self.index < self.query.len and std.ascii.isWhitespace(self.query[self.index])) self.index += 1;
        if (self.index == self.query.len) return null;
        const start = self.index;
        var quoted = false;
        while (self.index < self.query.len and (quoted or !std.ascii.isWhitespace(self.query[self.index]))) : (self.index += 1) {
            if (self.query[self.index] == '"') quoted = !quoted;
        }
        return self.query[start..self.index];
    }
};

fn unquote(value: []const u8) []const u8 {
    return std.mem.trim(u8, value, "\"");
}

pub fn parseSearchQuery(query: []const u8) ParsedQuery {
    var parsed = ParsedQuery{ .text = QueryBuf{} };
    var after_or = false;
    var it = QueryParts{ .query = query };
    while (it.next()) |part| {
        if (part[0] == '"' or (part.len > 5 and std.ascii.eqlIgnoreCase(part[0..5], "name:")) or (part.len > 5 and std.ascii.eqlIgnoreCase(part[0..5], "path:"))) {
            const field: ParsedQuery.Field = if (part[0] == '"') .text else if (std.ascii.toLower(part[0]) == 'n') .name else .path;
            const value = unquote(if (field == .text) part else part[5..]);
            parsed.require(field, value);
            if (value.len > 0) parsed.appendText(value, &after_or);
        } else if (part.len > 4 and std.ascii.eqlIgnoreCase(part[0..4], "tag:")) {
            parsed.requireTag(unquote(part[4..]));
        } else if (part.len >= 4 and std.ascii.eqlIgnoreCase(part[0..4], "cat:")) {
            if (ucs.lookupIgnoreCase(part[4..])) |category| {
                if (parsed.category != null and parsed.category.? != category) parsed.impossible = true;
                parsed.category = category;
            } else parsed.impossible = true;
        } else if (part.len >= 3 and std.ascii.eqlIgnoreCase(part[0..3], "ch:")) {
            if (parseChannelFilter(part[3..])) |ch| {
                if (parsed.channels != null and parsed.channels.? != ch) parsed.impossible = true;
                parsed.channels = ch;
            } else parsed.impossible = true;
        } else if (part.len >= 3 and std.ascii.eqlIgnoreCase(part[0..3], "sr:")) {
            if (parseSampleRateFilter(part[3..])) |sr| {
                if (parsed.sample_rate != null and parsed.sample_rate.? != sr) parsed.impossible = true;
                parsed.sample_rate = sr;
            } else parsed.impossible = true;
        } else if (part.len >= 5 and std.ascii.eqlIgnoreCase(part[0..5], "bits:")) {
            if (parseBitDepthFilter(part[5..])) |bits| {
                if (parsed.bit_depth != null and parsed.bit_depth.? != bits) parsed.impossible = true;
                parsed.bit_depth = bits;
            } else parsed.impossible = true;
        } else if (part.len >= 4 and std.ascii.eqlIgnoreCase(part[0..4], "fmt:")) {
            if (parseFormatFilter(part[4..])) |ext| {
                if (parsed.format_ext != null and !std.mem.eql(u8, parsed.format_ext.?, ext)) parsed.impossible = true;
                parsed.format_ext = ext;
            } else parsed.impossible = true;
        } else if (parseDurationFilter(part)) |filter| {
            // Zero denotes unknown duration in the catalog and an unbounded
            // upper limit in retrieval. Duration filters match known values.
            parsed.min_ms = @max(parsed.min_ms, 1);
            switch (filter.op) {
                .lt => {
                    if (filter.ms <= 1) {
                        parsed.impossible = true;
                    } else {
                        const exclusive_max = filter.ms - 1;
                        parsed.max_ms = if (parsed.max_ms == 0) exclusive_max else @min(parsed.max_ms, exclusive_max);
                    }
                },
                .gt => {
                    if (filter.ms == std.math.maxInt(i32)) {
                        parsed.impossible = true;
                    } else {
                        parsed.min_ms = @max(parsed.min_ms, filter.ms + 1);
                    }
                },
                .eq => {
                    parsed.min_ms = @max(parsed.min_ms, filter.ms -| 250);
                    const upper = filter.ms +| 250;
                    parsed.max_ms = if (parsed.max_ms == 0) upper else @min(parsed.max_ms, upper);
                },
            }
        } else if (part.len > 1 and part[0] == '-') {
            const norm = normalizeText(part[1..]);
            if (norm.len > 0) {
                if (parsed.excluded.len > 0) appendByte(&parsed.excluded, ' ');
                appendSlice(&parsed.excluded, norm.slice());
            }
        } else if (std.mem.eql(u8, part, "OR")) {
            // Uppercase only, between words; a leading or trailing OR is ignored.
            after_or = parsed.text.len > 0;
        } else {
            parsed.appendText(part, &after_or);
        }
    }
    if (parsed.max_ms != 0 and parsed.min_ms > parsed.max_ms) parsed.impossible = true;
    return parsed;
}

fn parseChannelFilter(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    if (std.ascii.eqlIgnoreCase(raw, "mono")) return 1;
    if (std.ascii.eqlIgnoreCase(raw, "stereo")) return 2;
    if (std.mem.eql(u8, raw, "5.1")) return 6;
    if (std.mem.eql(u8, raw, "7.1")) return 8;
    const n = std.fmt.parseInt(u32, raw, 10) catch return null;
    return if (n > 0 and n <= 256) n else null;
}

fn parseSampleRateFilter(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    var trimmed = raw;
    var scale: f64 = 1.0;
    if (trimmed.len >= 3 and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 3 ..], "khz")) {
        trimmed = trimmed[0 .. trimmed.len - 3];
        scale = 1000.0;
    } else if (trimmed.len >= 2 and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 2 ..], "hz")) {
        trimmed = trimmed[0 .. trimmed.len - 2];
    } else if (trimmed.len >= 1 and (trimmed[trimmed.len - 1] == 'k' or trimmed[trimmed.len - 1] == 'K')) {
        trimmed = trimmed[0 .. trimmed.len - 1];
        scale = 1000.0;
    }
    if (trimmed.len == 0) return null;
    const value = std.fmt.parseFloat(f64, trimmed) catch return null;
    if (!std.math.isFinite(value) or value <= 0) return null;
    const hz = @round(value * scale);
    if (hz < 1 or hz > 384_000) return null;
    return @intFromFloat(hz);
}

fn parseBitDepthFilter(raw: []const u8) ?u32 {
    if (raw.len == 0) return null;
    const n = std.fmt.parseInt(u32, raw, 10) catch return null;
    return if (n > 0 and n <= 64) n else null;
}

fn parseFormatFilter(raw: []const u8) ?[]const u8 {
    if (raw.len == 0) return null;
    const stripped = if (raw[0] == '.') raw[1..] else raw;
    for (AUDIO_EXTENSIONS) |ext| {
        if (std.ascii.eqlIgnoreCase(stripped, ext[1..])) return ext;
    }
    return null;
}

const DurationOp = enum { lt, gt, eq };
const DurationFilter = struct { op: DurationOp, ms: i32 };

pub fn parseDurationFilter(token: []const u8) ?DurationFilter {
    if (token.len < 2) return null;
    const op: DurationOp = switch (token[0]) {
        '<' => .lt,
        '>' => .gt,
        '=' => .eq,
        else => return null,
    };
    const ms = parseDurationMs(token[1..]) orelse return null;
    if (ms < 0) return null;
    return .{ .op = op, .ms = ms };
}

pub fn parseDurationMs(value: []const u8) ?i32 {
    if (value.len == 0) return null;
    if (std.mem.endsWith(u8, value, "ms")) {
        const milliseconds = std.fmt.parseInt(i32, value[0 .. value.len - 2], 10) catch return null;
        return if (milliseconds >= 0) milliseconds else null;
    }
    const raw = if (std.mem.endsWith(u8, value, "s")) value[0 .. value.len - 1] else value;
    const seconds = std.fmt.parseFloat(f64, raw) catch return null;
    if (!std.math.isFinite(seconds) or seconds < 0 or seconds > @as(f64, @floatFromInt(std.math.maxInt(i32))) / 1000.0) return null;
    return @intFromFloat(seconds * 1000.0);
}

// Keep sortable records small. Sorting Candidate values directly makes Zig's
// generic sort reserve more than a dispatch worker's stack because Candidate
// contains fixed path/name/search buffers.
const Ranked = struct {
    candidate_index: usize,
    class: u8,
    bm25: f64,
};

pub fn search(allocator: std.mem.Allocator, query: []const u8, folder_id: ?i32, out: [*]types.WSResult, max: usize) !usize {
    if (max == 0) return 0;
    const rows = try lexicalRows(allocator, query, folder_id, max);
    defer allocator.free(rows);
    return copyResults(rows, out, max);
}

fn lexicalRows(allocator: std.mem.Allocator, query: []const u8, folder_id: ?i32, limit: usize) ![]db.Candidate {
    try query_cancel.check();
    if (query.len > 4096) return error.QueryTooLong;
    const request = query_cancel.current;
    const revision = try db.catalogRevision();
    if (request) |r| if (r.lexical) |cache| {
        if (std.meta.eql(cache.revision, revision) and cache.folder_id == folder_id and cache.limit >= limit and std.mem.eql(u8, cache.query, query))
            return allocator.dupe(db.Candidate, cache.rows[0..@min(limit, cache.rows.len)]);
    };
    if (request == null) {
        const rows = try fetchLexicalRows(allocator, query, folder_id, limit);
        return allocator.realloc(rows, @min(limit, rows.len));
    }
    const stage_limit = @max(limit, MAX_CANDIDATES);
    const rows = try fetchLexicalRows(std.heap.c_allocator, query, folder_id, stage_limit);
    var cached = false;
    defer if (!cached) std.heap.c_allocator.free(rows);
    if (request) |r| {
        r.lexical_builds += 1;
        r.clearLexical();
        // ponytail: cache at most one bounded lexical stage per request, not a
        // global result cache with invalidation/eviction machinery.
        if (stage_limit <= MAX_CANDIDATES * 2 and std.meta.eql(revision, try db.catalogRevision())) {
            const owned_query = try std.heap.c_allocator.dupe(u8, query);
            errdefer std.heap.c_allocator.free(owned_query);
            r.lexical = .{
                .query = owned_query,
                .folder_id = folder_id,
                .limit = stage_limit,
                .revision = revision,
                .rows = rows,
            };
            cached = true;
        }
    }
    return allocator.dupe(db.Candidate, rows[0..@min(limit, rows.len)]);
}

fn fetchLexicalRows(allocator: std.mem.Allocator, query: []const u8, folder_id: ?i32, limit: usize) ![]db.Candidate {
    try query_cancel.check();
    const parsed = parseSearchQuery(query);
    if (parsed.impossible) return allocator.alloc(db.Candidate, 0);
    const raw_text = parsed.text.slice();
    const filter = parsed.toFilter(folder_id);
    if (raw_text.len == 0) {
        if (!parsed.hasFilter()) return allocator.alloc(db.Candidate, 0);
        const rows = try db.durationCandidates(allocator, filter, if (parsed.checksRows()) @min(MAX_CANDIDATES, @max(limit * 4, @as(usize, 32))) else limit);
        if (!parsed.checksRows()) return rows;
        var kept: usize = 0;
        for (rows) |row| {
            if (parsed.rejects(&row)) continue;
            rows[kept] = row;
            kept += 1;
            if (kept == limit) break;
        }
        return allocator.realloc(rows, kept);
    }

    var candidates: std.ArrayList(db.Candidate) = .empty;
    defer candidates.deinit(allocator);
    var ranked: std.ArrayList(Ranked) = .empty;
    defer ranked.deinit(allocator);
    var seen: std.AutoHashMap(i32, usize) = .init(allocator);
    defer seen.deinit();
    const candidate_limit = @min(MAX_CANDIDATES, @max(limit * 4, @as(usize, 32)));
    // Each `OR` alternative runs every stage into one ranked set; a row found
    // by several keeps its best tier and BM25.
    for (0..parsed.alternativeCount()) |alternative_index| {
        try addLexicalAlternative(allocator, &parsed, parsed.alternative(alternative_index), filter, limit, candidate_limit, &candidates, &ranked, &seen);
    }
    std.mem.sort(Ranked, ranked.items, candidates.items, rankedLessThan);
    const count = @min(limit, ranked.items.len);
    const rows = try allocator.alloc(db.Candidate, count);
    for (ranked.items[0..count], rows) |item, *row| row.* = candidates.items[item.candidate_index];
    return rows;
}

/// Adds one `OR` alternative's exact, FTS/synonym, gated trigram and typo
/// stages to the shared ranked set. Gates count only this alternative's rows.
fn addLexicalAlternative(
    allocator: std.mem.Allocator,
    parsed: *const ParsedQuery,
    raw_text: []const u8,
    filter: vector.Filter,
    limit: usize,
    candidate_limit: usize,
    candidates: *std.ArrayList(db.Candidate),
    ranked: *std.ArrayList(Ranked),
    seen: *std.AutoHashMap(i32, usize),
) !void {
    try query_cancel.check();
    const fts = buildFtsQuery(raw_text, false);
    const normalized = normalizeText(raw_text);
    if (fts.isEmpty()) return;
    const before = ranked.items.len;
    const exact = try db.exactNameCandidates(allocator, normalized.slice(), filter, candidate_limit);
    defer allocator.free(exact);
    for (exact) |*row| if (!parsed.rejects(row)) try addRanked(allocator, candidates, ranked, seen, row, 0);
    if (!(exact.len > 0 and limit == 1 and ranked.items.len > before)) {
        const primary = try db.unicodeCandidates(allocator, fts.slice(), filter, candidate_limit);
        defer allocator.free(primary);
        for (primary) |*row| if (!parsed.rejects(row)) try addRanked(allocator, candidates, ranked, seen, row, classify(normalized.slice(), row, true) orelse 3);
        const expanded = buildQuery(raw_text);
        if (primary.len < candidate_limit and !(exact.len > 0 and std.fs.path.extension(raw_text).len > 0) and !std.mem.eql(u8, expanded.slice(), fts.slice())) {
            const synonyms = try db.unicodeCandidates(allocator, expanded.slice(), filter, candidate_limit);
            defer allocator.free(synonyms);
            for (synonyms) |*row| if (!parsed.rejects(row)) try addRanked(allocator, candidates, ranked, seen, row, classify(normalized.slice(), row, true) orelse 3);
        }
    }

    // Gate the OR-union trigram scan to low-hit queries so queries that already
    // have strong exact/FTS5/synonym matches do not pay a full trigram sort.
    const trigram_threshold = @min(limit, @as(usize, 8));
    if (!(exact.len > 0 and (limit == 1 or std.fs.path.extension(raw_text).len > 0)) and ranked.items.len - before < trigram_threshold and normalized.len >= 3) {
        const tri_query = buildTrigramQuery(normalized.slice());
        if (!tri_query.isEmpty()) {
            const fuzzy = try db.trigramCandidates(allocator, tri_query.slice(), filter, candidate_limit);
            defer allocator.free(fuzzy);
            for (fuzzy) |*row| {
                try query_cancel.check();
                if (parsed.rejects(row)) continue;
                const class = classify(normalized.slice(), row, false) orelse continue;
                try addRanked(allocator, candidates, ranked, seen, row, class);
            }
        }
    }

    if (ranked.items.len == before) {
        var words = std.mem.tokenizeScalar(u8, normalized.slice(), ' ');
        var tokens: usize = 0;
        while (words.next()) |word| {
            if (tokens == 4) break;
            tokens += 1;
            const terms = try db.shortTypoTerms(allocator, word);
            defer {
                for (terms) |term| allocator.free(term);
                allocator.free(terms);
            }
            for (terms) |term| {
                const typo_query = buildFtsQuery(term, false);
                const rows = try db.unicodeCandidates(allocator, typo_query.slice(), filter, candidate_limit);
                defer allocator.free(rows);
                for (rows) |*row| {
                    if (parsed.rejects(row)) continue;
                    if (classify(normalized.slice(), row, false)) |class| try addRanked(allocator, candidates, ranked, seen, row, class);
                }
                if (ranked.items.len - before >= candidate_limit) break;
            }
        }
    }
}

const RRF_SCALE: u64 = 1_000_000_000;
const RRF_OFFSET: u64 = 60;
const NO_RANK = std.math.maxInt(usize);

const Fused = struct {
    candidate_index: usize,
    exact: bool,
    tier: u8 = 3,
    score: u64,
    lexical_rank: usize = NO_RANK,
    semantic_rank: usize = NO_RANK,
};

/// Attempts per hybrid search. Background scans and refinement bump the
/// catalog generation; a write landing between the lexical and semantic reads
/// retries with the same embedding instead of dropping semantic results.
const HYBRID_ATTEMPTS = 3;

/// Tests only: runs after each attempt's retrieval, before its revision check.
pub var test_after_hybrid_retrieval: ?*const fn () void = null;

pub fn searchWithEmbedding(
    allocator: std.mem.Allocator,
    query: []const u8,
    query_embedding: []const f32,
    folder_id: ?i32,
    out: [*]types.WSResult,
    max: usize,
) !usize {
    var attempt: usize = 1;
    while (true) : (attempt += 1) {
        return searchWithEmbeddingOnce(allocator, query, query_embedding, folder_id, out, max) catch |err| {
            if (err == error.StaleSemanticSnapshot and attempt < HYBRID_ATTEMPTS) continue;
            return err;
        };
    }
}

fn searchWithEmbeddingOnce(
    allocator: std.mem.Allocator,
    query: []const u8,
    query_embedding: []const f32,
    folder_id: ?i32,
    out: [*]types.WSResult,
    max: usize,
) !usize {
    try query_cancel.check();
    try vector.validateNormalized(query_embedding);
    if (max == 0) return 0;
    const parsed = parseSearchQuery(query);
    if (parsed.impossible) return 0;
    const raw_text = parsed.text.slice();
    // A vector is meaningful only for a text-bearing query. Duration-only
    // calls retain the established lexical listing behavior.
    if (raw_text.len == 0) return search(allocator, query, folder_id, out, max);

    const candidate_limit = @min(MAX_CANDIDATES, @max(max * 4, @as(usize, 32)));
    const lexical_revision = try db.catalogRevision();
    const lexical = try lexicalRows(allocator, query, folder_id, candidate_limit);
    defer allocator.free(lexical);
    const maybe_retrieval = try semantic.topK(allocator, query_embedding, parsed.toFilter(folder_id), candidate_limit);
    const retrieval = maybe_retrieval orelse return copyResults(lexical, out, max);
    defer allocator.free(retrieval.matches);

    const semantic_ids = try allocator.alloc(i32, retrieval.matches.len);
    defer allocator.free(semantic_ids);
    for (retrieval.matches, semantic_ids) |match, *id| id.* = match.file_id;
    const semantic_rows = try db.embeddings.candidatesForSemanticIds(allocator, semantic_ids, retrieval.model_id, retrieval.connection_serial);
    defer allocator.free(semantic_rows);

    var candidates: std.ArrayList(db.Candidate) = .empty;
    defer candidates.deinit(allocator);
    var fused: std.ArrayList(Fused) = .empty;
    defer fused.deinit(allocator);
    var by_id: std.AutoHashMap(i32, usize) = .init(allocator);
    defer by_id.deinit();

    for (lexical, 0..) |row, rank| {
        const index = fused.items.len;
        try candidates.append(allocator, row);
        errdefer _ = candidates.pop();
        try fused.append(allocator, .{
            .candidate_index = candidates.items.len - 1,
            .exact = parsed.exactInAnyAlternative(&row),
            .tier = parsed.classifyBest(&row, true) orelse 3,
            .score = reciprocalRank(rank),
            .lexical_rank = rank,
        });
        try by_id.put(row.file_id, index);
    }

    const SemanticRank = struct { rank: usize, score: f32, source_hash: i64 };
    var semantic_rank: std.AutoHashMap(i32, SemanticRank) = .init(allocator);
    defer semantic_rank.deinit();
    for (retrieval.matches, 0..) |match, rank| try semantic_rank.put(match.file_id, .{ .rank = rank, .score = match.score, .source_hash = match.source_content_hash });
    for (semantic_rows) |row| {
        if (parsed.rejects(&row)) continue;
        const semantic_item = semantic_rank.get(row.file_id) orelse continue;
        if (row.content_hash != semantic_item.source_hash) continue;
        const confidence = ranking.semanticConfidence(semantic_item.score);
        if (confidence == 0) continue;
        // Both channels now contribute on the same reciprocal-rank scale.
        const contribution = reciprocalRank(semantic_item.rank) * confidence / ranking.SCALE;
        // A fully confident semantic match competes with substring/path
        // matches (tier 2) on fused score instead of ranking below all of them.
        const semantic_tier: u8 = if (confidence == ranking.SCALE) 2 else 3;
        if (by_id.get(row.file_id)) |index| {
            fused.items[index].score += contribution;
            fused.items[index].tier = @min(fused.items[index].tier, semantic_tier);
            fused.items[index].semantic_rank = semantic_item.rank;
            continue;
        }
        const index = fused.items.len;
        try candidates.append(allocator, row);
        errdefer _ = candidates.pop();
        try fused.append(allocator, .{
            .candidate_index = candidates.items.len - 1,
            .exact = parsed.exactInAnyAlternative(&row),
            .tier = @min(semantic_tier, parsed.classifyBest(&row, true) orelse 3),
            .score = contribution,
            .semantic_rank = semantic_item.rank,
        });
        try by_id.put(row.file_id, index);
    }

    try query_cancel.check();
    if (@import("builtin").is_test) if (test_after_hybrid_retrieval) |hook| hook();
    if (!std.meta.eql(lexical_revision, try db.catalogRevision())) return error.StaleSemanticSnapshot;
    std.mem.sort(Fused, fused.items, candidates.items, fusedLessThan);
    const count = @min(max, fused.items.len);
    for (fused.items[0..count], 0..) |item, i| copyResult(&candidates.items[item.candidate_index], &out[i]);
    return count;
}

fn reciprocalRank(zero_based_rank: usize) u64 {
    return RRF_SCALE / (RRF_OFFSET + @as(u64, @intCast(zero_based_rank)) + 1);
}

fn isExactMatch(query: []const u8, row: *const db.Candidate) bool {
    const q = query;
    if (q.len == 0) return false;
    const raw_name = zSlice(&row.name);
    const name = normalizeText(raw_name);
    const stem = normalizeText(std.fs.path.stem(raw_name));
    return std.ascii.eqlIgnoreCase(q, name.slice()) or std.ascii.eqlIgnoreCase(q, stem.slice());
}

fn fusedLessThan(candidates: []db.Candidate, a: Fused, b: Fused) bool {
    if (a.exact != b.exact) return a.exact;
    if (a.tier != b.tier) return a.tier < b.tier;
    if (a.score != b.score) return a.score > b.score;
    if (a.lexical_rank != b.lexical_rank) return a.lexical_rank < b.lexical_rank;
    if (a.semantic_rank != b.semantic_rank) return a.semantic_rank < b.semantic_rank;
    const a_row = &candidates[a.candidate_index];
    const b_row = &candidates[b.candidate_index];
    const order = std.ascii.orderIgnoreCase(zSlice(&a_row.name), zSlice(&b_row.name));
    if (order != .eq) return order == .lt;
    return a_row.file_id < b_row.file_id;
}

fn addRanked(
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(db.Candidate),
    ranked: *std.ArrayList(Ranked),
    seen: *std.AutoHashMap(i32, usize),
    row: *const db.Candidate,
    class: u8,
) !void {
    if (seen.get(row.file_id)) |index| {
        ranked.items[index].class = @min(ranked.items[index].class, class);
        ranked.items[index].bm25 = @min(ranked.items[index].bm25, row.bm25);
        return;
    }
    const ranked_index = ranked.items.len;
    const candidate_index = candidates.items.len;
    try candidates.append(allocator, row.*);
    errdefer _ = candidates.pop();
    try ranked.append(allocator, .{ .candidate_index = candidate_index, .class = class, .bm25 = row.bm25 });
    try seen.put(row.file_id, ranked_index);
}

fn rankedLessThan(candidates: []db.Candidate, a: Ranked, b: Ranked) bool {
    if (a.class != b.class) return a.class < b.class;
    if (a.bm25 != b.bm25) return a.bm25 < b.bm25;
    const a_row = &candidates[a.candidate_index];
    const b_row = &candidates[b.candidate_index];
    const an = zSlice(&a_row.name);
    const bn = zSlice(&b_row.name);
    const order = std.ascii.orderIgnoreCase(an, bn);
    if (order != .eq) return order == .lt;
    return a_row.file_id < b_row.file_id;
}

fn classify(query: []const u8, row: *const db.Candidate, allow_fts: bool) ?u8 {
    const q = query;
    const raw_name = zSlice(&row.name);
    const name = normalizeText(raw_name);
    const stem = normalizeText(std.fs.path.stem(raw_name));
    const text = normalizeText(zSlice(&row.search_text));
    if (std.ascii.eqlIgnoreCase(q, name.slice()) or std.ascii.eqlIgnoreCase(q, stem.slice())) return 0;
    if (std.ascii.startsWithIgnoreCase(name.slice(), q)) return 1;
    if (std.ascii.findIgnoreCase(text.slice(), q) != null or std.ascii.findIgnoreCase(name.slice(), q) != null or allTokensPresent(q, text.slice())) return 2;
    if (allTokensNear(q, text.slice())) return 4;
    return if (allow_fts) 3 else null;
}

fn matchesExcluded(excluded: []const u8, row: *const db.Candidate) bool {
    if (excluded.len == 0) return false;
    const name = normalizeText(zSlice(&row.name));
    const text = normalizeText(zSlice(&row.search_text));
    var terms = std.mem.tokenizeScalar(u8, excluded, ' ');
    while (terms.next()) |term| {
        if (hasTokenPrefix(term, name.slice()) or hasTokenPrefix(term, text.slice())) return true;
    }
    return false;
}

/// Whether `phrase` occurs in `haystack` starting at a word boundary; like
/// other terms, its last word may be a prefix.
fn containsPhrase(haystack: []const u8, phrase: []const u8) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, start, phrase)) |i| {
        if (i == 0 or haystack[i - 1] == ' ') return true;
        start = i + 1;
    }
    return false;
}

fn hasTokenPrefix(prefix: []const u8, haystack: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, haystack, ' ');
    while (words.next()) |word| if (std.mem.startsWith(u8, word, prefix)) return true;
    return false;
}

fn allTokensPresent(query: []const u8, text: []const u8) bool {
    var queries = std.mem.tokenizeScalar(u8, query, ' ');
    var had_query = false;
    while (queries.next()) |q| {
        had_query = true;
        var words = std.mem.tokenizeScalar(u8, text, ' ');
        var found = false;
        while (words.next()) |word| if (std.mem.startsWith(u8, word, q)) {
            found = true;
            break;
        };
        if (!found) return false;
    }
    return had_query;
}

fn allTokensNear(query: []const u8, text: []const u8) bool {
    var queries = std.mem.tokenizeAny(u8, query, " ");
    var had_query = false;
    while (queries.next()) |q| {
        had_query = true;
        var words = std.mem.tokenizeAny(u8, text, " ");
        var found = false;
        while (words.next()) |word| {
            if (distanceAtMostOne(q, word)) {
                found = true;
                break;
            }
        }
        if (!found) return false;
    }
    return had_query;
}

pub const distanceAtMostOne = text_mod.distanceAtMostOne;

pub fn buildTrigramQuery(input: []const u8) QueryBuf {
    var result = QueryBuf{};
    var seen: [MAX_QUERY_LEN]u32 = undefined;
    var seen_count: usize = 0;
    var words = std.mem.tokenizeAny(u8, input, " ");
    while (words.next()) |word| {
        if (word.len < 3) continue;
        for (0..word.len - 2) |i| {
            const key = @as(u32, word[i]) | (@as(u32, word[i + 1]) << 8) | (@as(u32, word[i + 2]) << 16);
            if (std.mem.indexOfScalar(u32, seen[0..seen_count], key) != null) continue;
            if (seen_count == seen.len) break;
            seen[seen_count] = key;
            seen_count += 1;
            const needed: usize = 5 + (if (result.len > 0) @as(usize, 4) else 0);
            if (needed > result.buf.len - result.len) break;
            if (result.len > 0) appendSlice(&result, " OR ");
            appendByte(&result, '"');
            for (word[i .. i + 3]) |b| {
                if (b == '"') appendByte(&result, '"');
                appendByte(&result, b);
            }
            appendByte(&result, '"');
        }
    }
    return result;
}

pub fn listFolderPage(allocator: std.mem.Allocator, folder_id: i32, after_name: ?[]const u8, after_id: i32, out: [*]types.WSResult, max: usize) !usize {
    const rows = try db.listFolderPage(allocator, folder_id, after_name, after_id, max);
    defer allocator.free(rows);
    return copyResults(rows, out, max);
}

pub fn listFolder(allocator: std.mem.Allocator, folder_id: i32, out: [*]types.WSResult, max: usize) !usize {
    if (max == 0) return 0;
    const rows = try db.listFolder(allocator, folder_id, max);
    defer allocator.free(rows);
    return copyResults(rows, out, max);
}

fn copyResults(rows: []const db.Candidate, out: [*]types.WSResult, max: usize) usize {
    const count = @min(rows.len, max);
    for (rows[0..count], 0..) |*row, i| copyResult(row, &out[i]);
    return count;
}

pub fn copyResult(row: *const db.Candidate, out: *types.WSResult) void {
    out.file_id = row.file_id;
    out.folder_id = row.folder_id;
    out.path = row.path;
    out.name = row.name;
    out.duration_ms = row.duration_ms;
    out.content_hash = row.content_hash;
}

fn zSlice(buf: []const u8) []const u8 {
    return buf[0..(std.mem.indexOfScalar(u8, buf, 0) orelse buf.len)];
}

fn appendNormalizedPathText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), path: []const u8) !void {
    var prev: u8 = 0;
    var last_was_space = true;
    for (path) |raw| {
        const camel_boundary = !last_was_space and std.ascii.isUpper(raw) and std.ascii.isLower(prev);
        const ch = std.ascii.toLower(raw);
        if (isDelimiter(ch)) {
            if (!last_was_space) {
                try out.append(allocator, ' ');
                last_was_space = true;
            }
        } else {
            if (camel_boundary) try out.append(allocator, ' ');
            try out.append(allocator, ch);
            last_was_space = false;
        }
        prev = raw;
    }
    if (out.items.len > 0 and out.items[out.items.len - 1] == ' ') _ = out.pop();
}

const file_identity = @import("file_identity.zig");
pub const FAST_HASH_BLOCK_SIZE = file_identity.FAST_HASH_BLOCK_SIZE;
pub const FAST_HASH_MAX_READ = file_identity.FAST_HASH_MAX_READ;
pub const fastHashSampleOffsets = file_identity.fastHashSampleOffsets;

fn isAudioFile(name: []const u8) bool {
    for (AUDIO_EXTENSIONS) |ext| if (std.ascii.endsWithIgnoreCase(name, ext)) return true;
    return false;
}
