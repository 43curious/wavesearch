//! Descriptive metadata of an existing WAV: BWF `bext`, iXML (`USER` and
//! `ASWG`) and `LIST INFO`.
//!
//! Edits never move or rewrite audio. New chunks are appended and flushed, the
//! container size then takes them in, and only after that do the chunks they
//! replace become `JUNK`. An interruption leaves a readable file with the old
//! metadata, the new, or both.
const std = @import("std");
const ixml = @import("ixml.zig");
const ucs = @import("ucs.zig");
const wav_chunks = @import("wav_chunks.zig");
const appendChunk = @import("wav_export.zig").appendChunk;

const MAX_CHUNK = 2 * 1024 * 1024;
const BEXT_LEN = 602;
pub const MAX_VALUE = 16 * 1024;

/// Null leaves a field as it is; empty clears it.
pub const Fields = struct {
    description: ?[]const u8 = null,
    fxName: ?[]const u8 = null,
    catId: ?[]const u8 = null,
    keywords: ?[]const u8 = null,
    notes: ?[]const u8 = null,
    library: ?[]const u8 = null,
    creatorId: ?[]const u8 = null,
    sourceId: ?[]const u8 = null,
};

/// Where a field lives. The first iXML path is preferred when reading.
const Place = struct { paths: []const []const []const u8, info: ?*const [4]u8 = null };

fn places(comptime field: []const u8) Place {
    const map = .{
        .description = Place{ .paths = &.{ &.{ "USER", "DESCRIPTION" }, &.{ "BEXT", "BWF_DESCRIPTION" } }, .info = "ICMT" },
        .fxName = Place{ .paths = &.{ &.{ "USER", "FXNAME" }, &.{ "ASWG", "fxName" } }, .info = "INAM" },
        .catId = Place{ .paths = &.{ &.{ "USER", "CATID" }, &.{ "ASWG", "catId" } } },
        .keywords = Place{ .paths = &.{&.{ "USER", "KEYWORDS" }}, .info = "IKEY" },
        .notes = Place{ .paths = &.{ &.{ "USER", "NOTES" }, &.{ "ASWG", "notes" } } },
        .library = Place{ .paths = &.{ &.{ "USER", "LIBRARY" }, &.{ "ASWG", "library" } } },
        .creatorId = Place{ .paths = &.{ &.{ "ASWG", "creatorId" }, &.{ "USER", "CREATORID" } } },
        .sourceId = Place{ .paths = &.{ &.{ "ASWG", "sourceId" }, &.{ "USER", "SOURCEID" } } },
    };
    return @field(map, field);
}

const File = struct {
    handle: std.Io.File,
    io: std.Io,
    size: u64,
    end: u64,
    is_rf64: bool,
    bext: ?wav_chunks.Chunk = null,
    xml: ?wav_chunks.Chunk = null,
    info: ?wav_chunks.Chunk = null,

    pub fn readExact(self: File, offset: u64, dest: []u8) !void {
        if (try self.handle.readPositionalAll(self.io, dest, offset) != dest.len) return error.TruncatedChunk;
    }

    fn open(io: std.Io, path: []const u8, writes: bool) !File {
        var handle = try std.Io.Dir.openFileAbsolute(io, path, .{ .mode = if (writes) .read_write else .read_only });
        errdefer handle.close(io);
        var self: File = .{ .handle = handle, .io = io, .size = (try handle.stat(io)).size, .end = 0, .is_rf64 = false };
        var prefix: [wav_chunks.PREFIX_LEN]u8 = undefined;
        const prefix_len: usize = @intCast(@min(self.size, prefix.len));
        try self.readExact(0, prefix[0..prefix_len]);
        var walker = wav_chunks.Walker.init(prefix[0..prefix_len], self.size) catch return error.MetadataNotEditable;
        // Appending needs a little-endian RIFF that ends where the file does.
        if (walker.endian != .little or walker.is_wave64 or walker.end != self.size) return error.MetadataNotEditable;
        self.end = walker.end;
        self.is_rf64 = walker.is_rf64;
        var data = false;
        var count: usize = 0;
        while (walker.next(self) catch return error.MetadataNotEditable) |chunk| : (count += 1) {
            if (count == 65_536) return error.MetadataNotEditable;
            if (chunk.is("data")) data = true;
            if (chunk.is("bext") and self.bext == null) self.bext = chunk;
            if (chunk.is("iXML") and self.xml == null) self.xml = chunk;
            if (chunk.is("LIST") and self.info == null and chunk.size >= 4) {
                var kind: [4]u8 = undefined;
                try self.readExact(chunk.payload, &kind);
                if (std.mem.eql(u8, &kind, "INFO")) self.info = chunk;
            }
        }
        if (!data) return error.MetadataNotEditable;
        return self;
    }

    fn load(self: File, allocator: std.mem.Allocator, chunk: ?wav_chunks.Chunk) !?[]u8 {
        const found = chunk orelse return null;
        if (found.size > MAX_CHUNK) return error.MetadataNotEditable;
        const bytes = try allocator.alloc(u8, @intCast(found.size));
        errdefer allocator.free(bytes);
        try self.readExact(found.payload, bytes);
        return bytes;
    }
};

fn textUntilNul(bytes: []const u8) []const u8 {
    return bytes[0 .. std.mem.indexOfScalar(u8, bytes, 0) orelse bytes.len];
}

fn infoValue(info: []const u8, id: *const [4]u8) ?[]const u8 {
    var pos: usize = 4;
    while (pos + 8 <= info.len) {
        const size: usize = @min(std.mem.readInt(u32, info[pos + 4 ..][0..4], .little), info.len - pos - 8);
        if (std.mem.eql(u8, info[pos..][0..4], id)) return textUntilNul(info[pos + 8 ..][0..size]);
        pos += 8 + size + (size & 1);
    }
    return null;
}

/// Reads every field; missing ones are empty. Values live in `arena`.
pub fn read(arena: std.mem.Allocator, io: std.Io, path: []const u8) !Fields {
    var file = try File.open(io, path, false);
    defer file.handle.close(io);
    const bext = try file.load(arena, file.bext);
    const xml = textUntilNul((try file.load(arena, file.xml)) orelse "");
    const info = (try file.load(arena, file.info)) orelse "";
    var fields: Fields = .{};
    inline for (@typeInfo(Fields).@"struct".field_names) |name| {
        const place = comptime places(name);
        var value: []const u8 = "";
        for (place.paths) |element| {
            if (value.len > 0) break;
            value = try ixml.text(arena, (ixml.rawText(xml, element) catch null) orelse "");
        }
        if (comptime std.mem.eql(u8, name, "description")) if (value.len == 0) if (bext) |bytes| {
            value = textUntilNul(bytes[0..@min(256, bytes.len)]);
        };
        if (value.len == 0) if (place.info) |id| {
            value = infoValue(info, id) orelse "";
        };
        @field(fields, name) = if (std.unicode.utf8ValidateSlice(value)) value else "";
    }
    return fields;
}

/// The Universal Category System name for these fields, without an extension;
/// null without a category. Missing parts come from the file's present name.
pub fn ucsName(arena: std.mem.Allocator, path: []const u8, fields: Fields) !?[]const u8 {
    const stem = std.fs.path.stem(path);
    const present = ucs.fromFilename(stem);
    const category = (if (filled(fields.catId)) |id| ucs.lookupIgnoreCase(id) else present) orelse return null;
    var parts: [4]?[]const u8 = @splat(null);
    if (present != null) {
        var split = std.mem.splitScalar(u8, stem, '_');
        for (&parts) |*part| part.* = split.next();
    } else parts[1] = stem;
    var names: [3][]const u8 = undefined;
    for (&names, [_]?[]const u8{ fields.fxName, fields.creatorId, fields.sourceId }, parts[1..]) |*name, field, part| {
        const clean = try filenamePart(arena, filled(field) orelse part orelse "");
        name.* = if (clean.len > 0) clean else "NONE";
    }
    return try std.fmt.allocPrint(arena, "{s}_{s}_{s}_{s}", .{ ucs.entries[category].id, names[0], names[1], names[2] });
}

fn filled(value: ?[]const u8) ?[]const u8 {
    const text = std.mem.trim(u8, value orelse return null, " \t\r\n");
    return if (text.len > 0) text else null;
}

/// Underscores separate the parts; other systems forbid the rest.
fn filenamePart(arena: std.mem.Allocator, value: []const u8) ![]const u8 {
    const out = try arena.alloc(u8, @min(value.len, 96));
    for (value[0..out.len], out) |byte, *dest| dest.* = if (byte < 32 or std.mem.indexOfScalar(u8, "_/\\:*?\"<>|", byte) != null) ' ' else byte;
    var end = out.len;
    while (end > 0 and !std.unicode.utf8ValidateSlice(out[0..end])) end -= 1; // A cut can split a character.
    return std.mem.trim(u8, out[0..end], " .");
}

pub fn write(gpa: std.mem.Allocator, io: std.Io, path: []const u8, fields: Fields) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var file = try File.open(io, path, true);
    defer file.handle.close(io);

    var xml: []const u8 = textUntilNul((try file.load(arena, file.xml)) orelse ixml.EMPTY);
    if (std.mem.trim(u8, xml, " \t\r\n").len == 0) xml = ixml.EMPTY;
    if (!std.unicode.utf8ValidateSlice(xml)) return error.MetadataNotEditable;
    const old_info = try file.load(arena, file.info);
    var info = old_info;
    var changes = false;
    inline for (@typeInfo(Fields).@"struct".field_names) |name| if (@field(fields, name)) |raw| {
        if (raw.len > MAX_VALUE or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidMetadataValue;
        changes = true;
        const place = comptime places(name);
        var value = std.mem.trim(u8, raw, " \t\r\n");
        if (comptime std.mem.eql(u8, name, "catId")) {
            const entry: ?ucs.Entry = if (value.len == 0) null else ucs.entries[ucs.lookupIgnoreCase(value) orelse return error.UnknownCategory];
            value = if (entry) |found| found.id else "";
            const category = if (entry) |found| found.category else "";
            const subcategory = if (entry) |found| found.subcategory else "";
            xml = try edit(arena, xml, &.{ "USER", "CATEGORY" }, category);
            xml = try edit(arena, xml, &.{ "USER", "SUBCATEGORY" }, subcategory);
            xml = try edit(arena, xml, &.{ "ASWG", "category" }, category);
            xml = try edit(arena, xml, &.{ "ASWG", "subCategory" }, subcategory);
        }
        for (place.paths) |element| {
            // iXML's copy of the BWF description only follows it.
            xml = if (std.mem.eql(u8, element[0], "BEXT")) ixml.replace(arena, xml, element, value) catch return error.MetadataNotEditable else try edit(arena, xml, element, value);
        }
        if (place.info) |id| if (info) |bytes| {
            info = try replaceInfo(arena, bytes, id, value);
        };
    };
    if (!changes) return;

    var added: std.ArrayList(u8) = .empty;
    if (file.end & 1 != 0) try added.append(arena, 0); // An unpadded last chunk.
    try appendChunk(arena, &added, "iXML", &.{xml});
    const info_changed = info != null and !std.mem.eql(u8, info.?, old_info.?);
    if (info_changed) try appendChunk(arena, &added, "LIST", &.{info.?});
    var description: [256]u8 = @splat(0);
    if (fields.description) |raw| {
        const value = std.mem.trim(u8, raw, " \t\r\n");
        var len = @min(value.len, description.len);
        while (len > 0 and !std.unicode.utf8ValidateSlice(value[0..len])) len -= 1;
        @memcpy(description[0..len], value[0..len]);
        if (file.bext == null) {
            var bext: [BEXT_LEN]u8 = @splat(0);
            bext[0..256].* = description;
            try appendChunk(arena, &added, "bext", &.{&bext});
        } else if (file.bext.?.size < BEXT_LEN) return error.MetadataNotEditable;
    }

    const riff_size = file.end + added.items.len - 8;
    if (!file.is_rf64 and riff_size >= std.math.maxInt(u32)) return error.MetadataNotEditable;
    {
        errdefer file.handle.setLength(io, file.size) catch {};
        try file.handle.writePositionalAll(io, added.items, file.end);
        try file.handle.sync(io);
    }
    var size: [8]u8 = undefined;
    var short: [4]u8 = undefined;
    try file.readExact(4, &short);
    if (file.is_rf64 and std.mem.readInt(u32, &short, .little) == std.math.maxInt(u32)) {
        std.mem.writeInt(u64, &size, riff_size, .little);
        try file.handle.writePositionalAll(io, &size, 20);
    } else {
        std.mem.writeInt(u32, &short, std.math.cast(u32, riff_size) orelse return error.MetadataNotEditable, .little);
        try file.handle.writePositionalAll(io, &short, 4);
    }
    try file.handle.sync(io);
    if (fields.description != null) if (file.bext) |chunk| try file.handle.writePositionalAll(io, &description, chunk.payload);
    if (file.xml) |chunk| try file.handle.writePositionalAll(io, "JUNK", chunk.payload - 8);
    if (info_changed) try file.handle.writePositionalAll(io, "JUNK", file.info.?.payload - 8);
    try file.handle.sync(io);
}

fn edit(arena: std.mem.Allocator, xml: []const u8, path: []const []const u8, value: []const u8) ![]const u8 {
    // An empty value does not add an element.
    const result = if (value.len == 0) ixml.replace(arena, xml, path, value) else ixml.set(arena, xml, path, value);
    return result catch |err| switch (err) {
        error.OutOfMemory => err,
        error.MalformedXml => error.MetadataNotEditable,
    };
}

/// Rewrites one existing INFO value; documents without it stay as they are.
fn replaceInfo(arena: std.mem.Allocator, info: []const u8, id: *const [4]u8, value: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, info[0..4]);
    var pos: usize = 4;
    while (pos + 8 <= info.len) {
        const size: usize = std.mem.readInt(u32, info[pos + 4 ..][0..4], .little);
        if (size > info.len - pos - 8) return error.MetadataNotEditable;
        const name = info[pos..][0..4];
        if (!std.mem.eql(u8, name, id)) {
            try appendChunk(arena, &out, name, &.{info[pos + 8 ..][0..size]});
        } else if (value.len > 0) try appendChunk(arena, &out, name, &.{ value, "\x00" });
        pos += 8 + size + (size & 1);
    }
    return out.toOwnedSlice(arena);
}
