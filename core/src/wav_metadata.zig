const std = @import("std");
const Reader = @import("audio_file.zig").Reader;
const query = @import("query.zig");
const compressed_metadata = @import("compressed_metadata.zig");
const ucs = @import("ucs.zig");
const wave64 = @import("wave64.zig");

pub const MAX_CHUNKS = 65_536;
pub const FAST_BUDGET = 256 * 1024;
pub const NORMAL_BUDGET = 2 * 1024 * 1024;

pub const Technical = struct {
    channels: ?u32 = null,
    sample_rate: ?u32 = null,
    bit_depth: ?u32 = null,
    encoding: ?u32 = null, // 1 = integer PCM, 3 = IEEE float; NULL = unknown.
    limited: bool = false,
};

/// Seek over PCM/unknown chunks. Payload and header ceilings are independent;
/// limits are observable rather than pretending the description is complete.
pub fn read(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), reader: Reader, budget: usize, cancel: ?*const std.atomic.Value(bool)) !bool {
    return readWithCategory(allocator, all, description, null, reader, budget, cancel);
}

pub fn readWithCategory(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, reader: Reader, budget: usize, cancel: ?*const std.atomic.Value(bool)) !bool {
    if (reader.size >= wave64.HEADER_LEN) {
        var header: [wave64.HEADER_LEN]u8 = undefined;
        if (try reader.readAll(&header, 0) != header.len) return error.TruncatedMetadata;
        if (wave64.isHeader(&header)) return readWave64(allocator, all, description, ucs_id, reader, std.mem.readInt(u64, header[16..24], .little), budget, cancel);
    }
    if (reader.size < 12) return false;
    var riff: [12]u8 = undefined;
    if (try reader.readAll(&riff, 0) != riff.len) return error.TruncatedMetadata;
    const is_rf64 = std.mem.eql(u8, riff[0..4], "RF64");
    const endian: std.builtin.Endian = if (is_rf64 or std.mem.eql(u8, riff[0..4], "RIFF")) .little else if (std.mem.eql(u8, riff[0..4], "RIFX")) .big else return false;
    if (!std.mem.eql(u8, riff[8..12], "WAVE")) return false;
    const riff_size32 = std.mem.readInt(u32, riff[4..8], endian);
    var riff_end: u64 = @as(u64, riff_size32) + 8;
    var rf64_data_size: ?u64 = null;
    var position: u64 = 12;
    if (is_rf64) {
        if (reader.size < 12 + 8 + 28) return error.TruncatedMetadata;
        var ds64_hdr: [8]u8 = undefined;
        if (try reader.readAll(&ds64_hdr, 12) != 8) return error.TruncatedMetadata;
        if (!std.mem.eql(u8, ds64_hdr[0..4], "ds64")) return error.MalformedMetadata;
        const ds64_size: u64 = std.mem.readInt(u32, ds64_hdr[4..8], .little);
        if (ds64_size < 28) return error.MalformedMetadata;
        var ds64_body: [28]u8 = undefined;
        if (try reader.readAll(&ds64_body, 20) != 28) return error.TruncatedMetadata;
        const riff_size64 = std.mem.readInt(u64, ds64_body[0..8], .little);
        rf64_data_size = std.mem.readInt(u64, ds64_body[8..16], .little);
        if (riff_size32 == std.math.maxInt(u32)) {
            riff_end = std.math.add(u64, riff_size64, 8) catch return error.MalformedMetadata;
        }
        position = std.math.add(u64, 20, ds64_size + (ds64_size & 1)) catch return error.MalformedMetadata;
    }
    if (riff_end < position) return error.MalformedMetadata;
    if (riff_end > reader.size) return error.TruncatedMetadata;
    var remaining = budget;
    var chunks: usize = 0;
    var limited = false;
    while (position < riff_end and chunks < MAX_CHUNKS) : (chunks += 1) {
        try query.check();
        if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
        if (riff_end - position < 8) return error.TruncatedMetadata;
        var header: [8]u8 = undefined;
        if (try reader.readAll(&header, position) != header.len) return error.TruncatedMetadata;
        const id = header[0..4];
        const raw_size: u32 = std.mem.readInt(u32, header[4..8], endian);
        const size: u64 = if (is_rf64 and raw_size == std.math.maxInt(u32) and std.mem.eql(u8, id, "data"))
            (rf64_data_size orelse return error.MalformedMetadata)
        else
            raw_size;
        const payload = position + 8;
        const padded = std.math.add(u64, size, size & 1) catch return error.MalformedMetadata;
        const next = std.math.add(u64, payload, padded) catch return error.MalformedMetadata;
        if (next > riff_end) return error.TruncatedMetadata;
        limited = (try metadataChunk(allocator, all, description, ucs_id, reader, id, payload, size, endian, &remaining, cancel)) or limited;
        position = next;
    }
    return limited or position < riff_end;
}

/// Same descriptive chunks as RIFF, addressed by Wave64 GUIDs.
fn readWave64(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, reader: Reader, end: u64, budget: usize, cancel: ?*const std.atomic.Value(bool)) !bool {
    if (end < wave64.HEADER_LEN) return error.MalformedMetadata;
    if (end > reader.size) return error.TruncatedMetadata;
    var remaining = budget;
    var limited = false;
    var position: u64 = wave64.HEADER_LEN;
    var chunks: usize = 0;
    while (position < end and chunks < MAX_CHUNKS) : (chunks += 1) {
        try query.check();
        if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
        if (end - position < wave64.CHUNK_HEADER_LEN) return error.TruncatedMetadata;
        var header: [wave64.CHUNK_HEADER_LEN]u8 = undefined;
        if (try reader.readAll(&header, position) != header.len) return error.TruncatedMetadata;
        const chunk = wave64.chunk(&header, position, end) catch return error.TruncatedMetadata;
        if (chunk.id) |id| limited = (try metadataChunk(allocator, all, description, ucs_id, reader, &id, chunk.payload, chunk.size, .little, &remaining, cancel)) or limited;
        position = chunk.next;
    }
    return limited or position < end;
}

/// Indexes one descriptive chunk within the shared payload budget; other
/// chunk IDs are skipped. Returns whether the budget truncated it.
fn metadataChunk(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, reader: Reader, id: *const [4]u8, payload: u64, size: u64, endian: std.builtin.Endian, remaining: *usize, cancel: ?*const std.atomic.Value(bool)) !bool {
    const is_id3 = std.mem.eql(u8, id, "id3 ") or std.mem.eql(u8, id, "ID3 ");
    if (!(std.mem.eql(u8, id, "bext") or std.mem.eql(u8, id, "iXML") or std.mem.eql(u8, id, "_PMX") or std.mem.eql(u8, id, "axml") or std.mem.eql(u8, id, "LIST") or is_id3)) return false;
    const wanted: usize = @intCast(@min(size, remaining.*));
    var limited = wanted < size;
    if (wanted == 0) return limited;
    const bytes = try allocator.alloc(u8, wanted);
    defer allocator.free(bytes);
    if (try reader.readAll(bytes, payload) != wanted) return error.TruncatedMetadata;
    if (std.mem.eql(u8, id, "bext")) {
        // Description, originator, originator reference and coding history.
        // Origination date/time and the binary time reference, version and
        // UMID are machine values that would only add search noise.
        for ([_][2]usize{ .{ 0, 256 }, .{ 256, 288 }, .{ 288, 320 }, .{ 602, bytes.len } }, 0..) |bounds, index| {
            if (bounds[0] >= bytes.len) continue;
            const slice = bytes[bounds[0]..@min(bounds[1], bytes.len)];
            const value = slice[0 .. std.mem.indexOfScalar(u8, slice, 0) orelse slice.len];
            // A numeric/hex originator reference is an ID, not a word.
            if (index == 2 and machineValue(value)) continue;
            try clean(allocator, all, value);
            if (index == 0) try clean(allocator, description, value);
        }
    } else if (std.mem.eql(u8, id, "LIST")) {
        limited = (try list(allocator, all, description, bytes, endian)) or limited;
    } else if (is_id3) {
        limited = (compressed_metadata.readId3BytesWithCategory(allocator, all, description, ucs_id, bytes, remaining.*) catch true) or limited;
    } else limited = (try encodedXml(allocator, all, description, ucs_id, bytes, cancel orelse reader.cancel)) or limited;
    remaining.* -= wanted;
    return limited;
}

fn list(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), bytes: []const u8, endian: std.builtin.Endian) !bool {
    if (bytes.len < 4) return true;
    const is_info = std.mem.eql(u8, bytes[0..4], "INFO");
    const is_adtl = std.mem.eql(u8, bytes[0..4], "adtl");
    if (!is_info and !is_adtl) return false;
    var pos: usize = 4;
    while (pos + 8 <= bytes.len) {
        const id = bytes[pos..][0..4];
        const size: usize = std.mem.readInt(u32, bytes[pos + 4 ..][0..4], endian);
        pos += 8;
        const end = pos + @min(size, bytes.len - pos);
        if (is_info) {
            try clean(allocator, all, bytes[pos..end]);
            if (std.mem.eql(u8, id, "INAM") or std.mem.eql(u8, id, "ICMT") or std.mem.eql(u8, id, "ISBJ") or std.mem.eql(u8, id, "IKEY")) try clean(allocator, description, bytes[pos..end]);
        } else {
            // LIST adtl cue/region labels: labl/note start after 4-byte cue ID; ltxt after 20-byte header.
            const text_skip: ?usize = if (std.mem.eql(u8, id, "labl") or std.mem.eql(u8, id, "note"))
                4
            else if (std.mem.eql(u8, id, "ltxt"))
                20
            else
                null;
            if (text_skip) |skip| if (end > pos + skip) {
                const raw = bytes[pos + skip .. end];
                const text = raw[0 .. std.mem.indexOfScalar(u8, raw, 0) orelse raw.len];
                try clean(allocator, all, text);
                try clean(allocator, description, text);
            };
        }
        if (size > bytes.len - pos) return true;
        pos += size + (size & 1);
    }
    return pos != bytes.len;
}

/// Preserve valid UTF-8 scalars. Invalid bytes/control characters separate words;
/// only ASCII case is folded here, leaving Unicode tokenization to SQLite.
pub fn clean(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
    var pos: usize = 0;
    var separator = out.items.len > 0;
    while (pos < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[pos]) catch {
            separator = true;
            pos += 1;
            continue;
        };
        if (len > bytes.len - pos) break;
        const scalar = std.unicode.utf8Decode(bytes[pos..][0..len]) catch {
            separator = true;
            pos += 1;
            continue;
        };
        const keep = if (scalar < 128) std.ascii.isAlphanumeric(@intCast(scalar)) else scalar > 0x9f and scalar != 0xa0 and scalar != 0x2028 and scalar != 0x2029 and scalar != 0xfeff;
        if (keep) {
            if (separator and out.items.len > 0) try out.append(allocator, ' ');
            if (len == 1) try out.append(allocator, std.ascii.toLower(bytes[pos])) else try out.appendSlice(allocator, bytes[pos..][0..len]);
            separator = false;
        } else separator = true;
        pos += len;
    }
}

fn descriptive(name: []const u8) bool {
    const local = if (std.mem.lastIndexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
    for ([_][]const u8{ "DESCRIPTION", "BWF_DESCRIPTION", "NOTE", "NOTES", "COMMENT", "LOGCOMMENT", "TITLE", "SUBJECT", "KEYWORDS", "FXNAME", "ASWG_FXNAME", "SM_DESCRIPTION" }) |key| if (std.ascii.eqlIgnoreCase(local, key)) return true;
    return false;
}

fn isCatIdTag(name: []const u8) bool {
    const local = if (std.mem.lastIndexOfScalar(u8, name, ':')) |i| name[i + 1 ..] else name;
    const stripped = if (std.ascii.startsWithIgnoreCase(local, "SM_")) local[3..] else if (std.ascii.startsWithIgnoreCase(local, "ASWG_")) local[5..] else if (std.ascii.startsWithIgnoreCase(local, "UCS_")) local[4..] else local;
    return std.ascii.eqlIgnoreCase(stripped, "CATID");
}

fn captureCatId(ucs_id: ?*?u32, raw: []const u8) void {
    const target = ucs_id orelse return;
    if (target.* != null) return;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len > 0) target.* = ucs.lookupIgnoreCase(trimmed);
}

// UTF-16 byte order comes only from a BOM. Decode one budgeted payload before
// parsing markup so NUL bytes cannot turn element names into searchable text.
fn encodedXml(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, bytes: []const u8, cancel: ?*const std.atomic.Value(bool)) !bool {
    // A UTF-32LE BOM shares UTF-16LE's prefix; do not misinterpret its code units.
    if (std.mem.startsWith(u8, bytes, "\xff\xfe\x00\x00") or std.mem.startsWith(u8, bytes, "\x00\x00\xfe\xff")) return true;
    const endian: std.builtin.Endian = if (std.mem.startsWith(u8, bytes, "\xff\xfe")) .little else if (std.mem.startsWith(u8, bytes, "\xfe\xff")) .big else return xml(allocator, all, description, ucs_id, bytes);
    if (bytes.len % 2 != 0) return true;
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(allocator);
    var pos: usize = 2;
    var count: usize = 0;
    while (pos < bytes.len) : (count += 1) {
        if (count % 1024 == 0) {
            try query.check();
            if (cancel) |token| if (token.load(.acquire)) return error.Cancelled;
        }
        const first = std.mem.readInt(u16, bytes[pos..][0..2], endian);
        pos += 2;
        var scalar: u21 = first;
        if (std.unicode.utf16IsHighSurrogate(first)) {
            if (bytes.len - pos < 2) return true;
            const pair = [2]u16{ first, std.mem.readInt(u16, bytes[pos..][0..2], endian) };
            scalar = std.unicode.utf16DecodeSurrogatePair(&pair) catch return true;
            pos += 2;
        }
        var encoded: [4]u8 = undefined;
        const len = std.unicode.utf8Encode(scalar, &encoded) catch return true;
        try decoded.appendSlice(allocator, encoded[0..len]);
    }
    return xml(allocator, all, description, ucs_id, decoded.items);
}

// A bounded text extractor, not an XML validator. Only recognized descriptive
// attribute values join character data; markup and namespace declarations stay
// out of search. No DTD expansion or external resource access is performed.
fn xml(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, bytes: []const u8) !bool {
    var stack: [32]bool = undefined;
    var cat_stack: [32]bool = undefined;
    var depth: usize = 0;
    var pos: usize = 0;
    var limited = false;
    while (pos < bytes.len) {
        try query.check();
        if (bytes[pos] != '<') {
            const end = if (std.mem.indexOfScalarPos(u8, bytes, pos, '<')) |i| i else bytes.len;
            const in_description = depth > 0 and stack[depth - 1];
            if (in_description or !machineValue(bytes[pos..end])) try characterData(allocator, all, bytes[pos..end], true);
            if (in_description) try characterData(allocator, description, bytes[pos..end], true);
            if (depth > 0 and cat_stack[depth - 1]) captureCatId(ucs_id, bytes[pos..end]);
            pos = end;
            continue;
        }
        if (std.mem.startsWith(u8, bytes[pos..], "<!--")) {
            pos = (std.mem.indexOfPos(u8, bytes, pos + 4, "-->") orelse return true) + 3;
            continue;
        }
        if (std.mem.startsWith(u8, bytes[pos..], "<![CDATA[")) {
            const end = std.mem.indexOfPos(u8, bytes, pos + 9, "]]>") orelse return true;
            const in_description = depth > 0 and stack[depth - 1];
            if (in_description or !machineValue(bytes[pos + 9 .. end])) try characterData(allocator, all, bytes[pos + 9 .. end], false);
            if (in_description) try characterData(allocator, description, bytes[pos + 9 .. end], false);
            if (depth > 0 and cat_stack[depth - 1]) captureCatId(ucs_id, bytes[pos + 9 .. end]);
            pos = end + 3;
            continue;
        }
        var end = pos + 1;
        var quote: u8 = 0;
        var subset: usize = 0;
        while (end < bytes.len) : (end += 1) {
            const ch = bytes[end];
            if (quote != 0) {
                if (ch == quote) quote = 0;
            } else if (ch == '"' or ch == '\'') {
                quote = ch;
            } else if (ch == '[') {
                subset += 1;
            } else if (ch == ']' and subset > 0) {
                subset -= 1;
            } else if (ch == '>' and subset == 0) break;
        }
        if (end == bytes.len) return true;
        const tag = std.mem.trim(u8, bytes[pos + 1 .. end], " \t\r\n");
        if (tag.len > 0 and tag[0] == '/') {
            if (depth == 0) return true;
            depth -= 1;
        } else if (tag.len > 0 and tag[0] != '?' and tag[0] != '!') {
            const name_end = std.mem.indexOfAny(u8, tag, " \t\r\n/") orelse tag.len;
            limited = (try attributes(allocator, all, description, ucs_id, tag[name_end..])) or limited;
            if (!std.mem.endsWith(u8, tag, "/")) {
                if (depth == stack.len) return true;
                stack[depth] = (depth > 0 and stack[depth - 1]) or descriptive(tag[0..name_end]);
                cat_stack[depth] = isCatIdTag(tag[0..name_end]);
                depth += 1;
            }
        }
        pos = end + 1;
    }
    return limited or depth != 0;
}

/// UUIDs, timecodes, dates, sample counts and hex IDs in technical XML
/// fields (8+ characters of digits, hex letters and separators) add only
/// noise to the trigram index. Short values such as scene/take numbers stay.
fn machineValue(raw: []const u8) bool {
    const value = std.mem.trim(u8, raw, " \t\r\n");
    if (value.len < 8) return false;
    var digit = false;
    for (value) |ch| {
        if (std.ascii.isDigit(ch)) {
            digit = true;
        } else if (!std.ascii.isHex(ch) and std.mem.indexOfScalar(u8, ":;.,-_/+ ", ch) == null) return false;
    }
    return digit;
}

fn attributes(allocator: std.mem.Allocator, all: *std.ArrayList(u8), description: *std.ArrayList(u8), ucs_id: ?*?u32, bytes: []const u8) !bool {
    var rest = bytes;
    while (true) {
        try query.check();
        rest = std.mem.trimStart(u8, rest, " \t\r\n");
        if (rest.len == 0 or std.mem.eql(u8, rest, "/")) return false;
        const name_end = std.mem.indexOfAny(u8, rest, "= \t\r\n/") orelse return true;
        if (name_end == 0) return true;
        const name = rest[0..name_end];
        rest = std.mem.trimStart(u8, rest[name_end..], " \t\r\n");
        if (rest.len == 0 or rest[0] != '=') return true;
        rest = std.mem.trimStart(u8, rest[1..], " \t\r\n");
        if (rest.len == 0 or (rest[0] != '\'' and rest[0] != '"')) return true;
        const quote = rest[0];
        rest = rest[1..];
        const end = std.mem.indexOfScalar(u8, rest, quote) orelse return true;
        const prefix_end = std.mem.indexOfScalar(u8, name, ':') orelse name.len;
        if (!std.ascii.eqlIgnoreCase(name[0..prefix_end], "xmlns") and descriptive(name)) {
            try characterData(allocator, all, rest[0..end], true);
            try characterData(allocator, description, rest[0..end], true);
        } else if (!std.ascii.eqlIgnoreCase(name[0..prefix_end], "xmlns") and isCatIdTag(name)) {
            captureCatId(ucs_id, rest[0..end]);
        }
        rest = rest[end + 1 ..];
        if (rest.len > 0 and std.mem.indexOfScalar(u8, " \t\r\n/", rest[0]) == null) return true;
    }
}

fn characterData(allocator: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8, entities: bool) !void {
    if (!entities) return clean(allocator, out, bytes);
    // Decode into one bounded scratch buffer so an entity inside a word does
    // not introduce artificial spaces (e.g. explos&#xF3;n).
    var decoded: std.ArrayList(u8) = .empty;
    defer decoded.deinit(allocator);
    var pos: usize = 0;
    while (pos < bytes.len) {
        if (bytes[pos] != '&') {
            try decoded.append(allocator, bytes[pos]);
            pos += 1;
            continue;
        }
        const relative_end = std.mem.indexOfScalar(u8, bytes[pos + 1 .. @min(bytes.len, pos + 18)], ';') orelse {
            try decoded.append(allocator, ' ');
            pos += 1;
            continue;
        };
        const end = pos + 1 + relative_end;
        const name = bytes[pos + 1 .. end];
        const scalar: ?u21 = if (std.mem.eql(u8, name, "amp")) '&' else if (std.mem.eql(u8, name, "lt")) '<' else if (std.mem.eql(u8, name, "gt")) '>' else if (std.mem.eql(u8, name, "quot")) '"' else if (std.mem.eql(u8, name, "apos")) '\'' else if (std.mem.startsWith(u8, name, "#x")) std.fmt.parseInt(u21, name[2..], 16) catch null else if (std.mem.startsWith(u8, name, "#")) std.fmt.parseInt(u21, name[1..], 10) catch null else null;
        if (scalar) |value| {
            var encoded: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(value, &encoded) catch {
                try decoded.append(allocator, ' ');
                pos = end + 1;
                continue;
            };
            try decoded.appendSlice(allocator, encoded[0..len]);
        } else try decoded.append(allocator, ' ');
        pos = end + 1;
    }
    try clean(allocator, out, decoded.items);
}

test "XML extraction bounds nesting and entities and preserves valid character data" {
    const allocator = std.testing.allocator;
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    try std.testing.expect(!try xml(allocator, &all, &description, null, "<!DOCTYPE x [<!ENTITY secret SYSTEM 'file:///etc/passwd'>]><x><dc:description language='attribute > noise'>caf&#233; &secret; <![CDATA[東京]]></dc:description><PRIVATE>море</PRIVATE></x>"));
    try std.testing.expectEqualStrings("café 東京 море", all.items);
    try std.testing.expectEqualStrings("café 東京", description.items);
    try std.testing.expect(try xml(allocator, &all, &description, null, "<x><NOTE>partial<!-- missing end"));
    try clean(allocator, &all, "x\xff\xc0\x80y\xe2\x82");
    try std.testing.expect(std.unicode.utf8ValidateSlice(all.items));
    var deep: [128]u8 = undefined;
    for (0..32) |i| @memcpy(deep[i * 4 ..][0..4], "<xx>");
    try std.testing.expect(try xml(allocator, &all, &description, null, &deep));
}

test "descriptive XML attributes preserve entities and Unicode without indexing namespace or quoted decoys" {
    const a = std.testing.allocator;
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(a);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(a);
    const text = "<!DOCTYPE r [<!ENTITY hidden SYSTEM 'file:///not-opened'>]><r xmlns:TITLE='namespacejunk' dc:title = 'caf&#233; &amp; lluvia' private=\"dc:title='quotedjunk'\"><item dm:logComment=\"東京 &lt;sea&gt; &#x1F30A; &hidden;\"/><NOTE>tail</NOTE><PRIVATE>privateword</PRIVATE></r>";
    try std.testing.expect(!try xml(a, &all, &description, null, text));
    try std.testing.expectEqualStrings("café lluvia 東京 sea 🌊 tail privateword", all.items);
    try std.testing.expectEqualStrings("café lluvia 東京 sea 🌊 tail", description.items);
    for ([_][]const u8{ "<r TITLE=unquoted><NOTE>survives</NOTE></r>", "<r invalid><NOTE>survives</NOTE></r>", "<r TITLE='first'NOTE='decoy'><NOTE>survives</NOTE></r>" }) |malformed| {
        all.clearRetainingCapacity();
        description.clearRetainingCapacity();
        try std.testing.expect(try xml(a, &all, &description, null, malformed));
        try std.testing.expect(std.mem.endsWith(u8, description.items, "survives"));
        try std.testing.expect(std.mem.indexOf(u8, all.items, "decoy") == null);
    }
}
