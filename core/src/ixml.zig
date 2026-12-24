//! Minimal edits to an iXML document: find an element by its path below the
//! root and replace or add its text, leaving every other byte as it was.
const std = @import("std");

pub const EMPTY = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<BWFXML>\n</BWFXML>\n";

const Element = struct {
    /// Bounds of the whole element and of what is between its tags.
    start: usize,
    inner: usize,
    inner_end: usize,
    end: usize,
    name: []const u8,

    fn selfClosing(self: Element) bool {
        return self.inner_end == self.end;
    }
};

/// The first element at `path`; an empty path finds the root.
fn find(xml: []const u8, path: []const []const u8) error{MalformedXml}!?Element {
    var depth: usize = 0; // Open elements.
    var matched: usize = 0; // How many of them follow the path, counting the root.
    var found: ?Element = null;
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, xml, pos, '<')) |start| {
        const rest = xml[start..];
        inline for (.{ .{ "<!--", "-->" }, .{ "<![CDATA[", "]]>" }, .{ "<?", "?>" }, .{ "<!", ">" } }) |skip| {
            if (std.mem.startsWith(u8, rest, skip[0])) {
                pos = (std.mem.indexOfPos(u8, xml, start + skip[0].len, skip[1]) orelse return error.MalformedXml) + skip[1].len;
                break;
            }
        } else {
            var end = start + 1;
            var quote: u8 = 0;
            while (end < xml.len and (quote != 0 or xml[end] != '>')) : (end += 1) {
                if (quote != 0) {
                    if (xml[end] == quote) quote = 0;
                } else if (xml[end] == '"' or xml[end] == '\'') quote = xml[end];
            }
            if (end == xml.len) return error.MalformedXml;
            pos = end + 1;
            const tag = xml[start + 1 .. end];
            if (tag.len == 0) return error.MalformedXml;
            if (tag[0] == '/') {
                if (depth == 0) return error.MalformedXml;
                if (found) |*element| if (depth == path.len + 1 and matched == depth) {
                    if (!std.mem.eql(u8, std.mem.trim(u8, tag[1..], " \t\r\n"), element.name)) return error.MalformedXml;
                    element.inner_end = start;
                    element.end = pos;
                    return element.*;
                };
                if (matched == depth) matched -= 1;
                depth -= 1;
                continue;
            }
            const closed = tag[tag.len - 1] == '/';
            const name = tag[0 .. std.mem.indexOfAny(u8, tag, " \t\r\n/") orelse tag.len];
            const follows = matched == depth and depth <= path.len and (depth == 0 or std.mem.eql(u8, name, path[depth - 1]));
            depth += 1;
            if (follows) matched += 1;
            if (follows and depth == path.len + 1) {
                found = .{ .start = start, .inner = pos, .inner_end = pos, .end = pos, .name = name };
                if (closed) return found;
            }
            if (closed) {
                if (follows) matched -= 1;
                depth -= 1;
            }
        }
    }
    if (depth != 0) return error.MalformedXml;
    return null;
}

/// Walks sibling elements, such as the contents `rawText` returned.
pub const Elements = struct {
    rest: []const u8,

    pub fn next(self: *Elements) error{MalformedXml}!?[]const u8 {
        const element = (try find(self.rest, &.{})) orelse return null;
        defer self.rest = self.rest[element.end..];
        return self.rest[element.start..element.end];
    }
};

pub fn elements(siblings: []const u8) Elements {
    return .{ .rest = siblings };
}

/// Text inside the element, without markup inside it being interpreted.
pub fn rawText(xml: []const u8, path: []const []const u8) !?[]const u8 {
    const element = (try find(xml, path)) orelse return null;
    return xml[element.inner..element.inner_end];
}

/// Character data as plain text: comments and tags dropped, entities decoded.
pub fn text(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pos: usize = 0;
    while (pos < raw.len) {
        const rest = raw[pos..];
        if (std.mem.startsWith(u8, rest, "<![CDATA[")) {
            const end = std.mem.indexOf(u8, rest, "]]>") orelse rest.len;
            try out.appendSlice(allocator, rest[9..end]);
            pos += @min(end + 3, rest.len);
        } else if (rest[0] == '<') {
            const closing: []const u8 = if (std.mem.startsWith(u8, rest, "<!--")) "-->" else ">";
            pos += (std.mem.indexOf(u8, rest, closing) orelse rest.len - closing.len) + closing.len;
        } else if (rest[0] == '&') {
            const end = std.mem.indexOfScalar(u8, rest[0..@min(rest.len, 12)], ';') orelse {
                try out.append(allocator, '&');
                pos += 1;
                continue;
            };
            if (entity(rest[1..end])) |scalar| {
                var encoded: [4]u8 = undefined;
                const len = std.unicode.utf8Encode(scalar, &encoded) catch 0;
                try out.appendSlice(allocator, encoded[0..len]);
            } else try out.appendSlice(allocator, rest[0 .. end + 1]);
            pos += end + 1;
        } else {
            try out.append(allocator, rest[0]);
            pos += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn entity(name: []const u8) ?u21 {
    const known = .{ .{ "amp", '&' }, .{ "lt", '<' }, .{ "gt", '>' }, .{ "quot", '"' }, .{ "apos", '\'' } };
    inline for (known) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    if (std.mem.startsWith(u8, name, "#x")) return std.fmt.parseInt(u21, name[2..], 16) catch null;
    if (std.mem.startsWith(u8, name, "#")) return std.fmt.parseInt(u21, name[1..], 10) catch null;
    return null;
}

fn escape(out: *std.ArrayList(u8), allocator: std.mem.Allocator, plain: []const u8) !void {
    for (plain) |byte| switch (byte) {
        '&' => try out.appendSlice(allocator, "&amp;"),
        '<' => try out.appendSlice(allocator, "&lt;"),
        '>' => try out.appendSlice(allocator, "&gt;"),
        0...8, 11, 12, 14...31 => {},
        else => try out.append(allocator, byte),
    };
}

/// Replaces the element's contents, or adds it under its parent, which is added too.
/// The caller owns the returned document.
pub fn set(allocator: std.mem.Allocator, xml: []const u8, path: []const []const u8, plain: []const u8) ![]u8 {
    var value: std.ArrayList(u8) = .empty;
    defer value.deinit(allocator);
    try escape(&value, allocator, plain);
    var missing = path.len;
    const target = while (true) : (missing -= 1) {
        if (try find(xml, path[0..missing])) |element| break element;
        if (missing == 0) return error.MalformedXml;
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.appendSlice(allocator, xml[0..target.start]);
    // Rewritten so that a self-closing element can hold contents.
    const opening = xml[target.start..target.inner];
    if (target.selfClosing()) try out.print(allocator, "{s}>", .{std.mem.trimEnd(u8, opening[0 .. opening.len - 1], "/ \t\r\n")}) else try out.appendSlice(allocator, opening);
    if (missing != path.len) {
        try out.appendSlice(allocator, xml[target.inner..target.inner_end]);
        for (path[missing..]) |name| try out.print(allocator, "<{s}>", .{name});
    }
    try out.appendSlice(allocator, value.items);
    var index = path.len;
    while (index > missing) : (index -= 1) try out.print(allocator, "</{s}>", .{path[index - 1]});
    if (missing != path.len) try out.append(allocator, '\n');
    try out.print(allocator, "</{s}>", .{target.name});
    try out.appendSlice(allocator, xml[target.end..]);
    return out.toOwnedSlice(allocator);
}

/// Like `set`, but does nothing when the document has no such element.
pub fn replace(allocator: std.mem.Allocator, xml: []const u8, path: []const []const u8, plain: []const u8) ![]u8 {
    if (try find(xml, path) == null) return allocator.dupe(u8, xml);
    return set(allocator, xml, path, plain);
}

test "iXML edits change one element and keep the rest" {
    const allocator = std.testing.allocator;
    const source = "<?xml version=\"1.0\"?><BWFXML><!-- <USER> --><NOTE a='>'>keep</NOTE><USER kind=\"x\"><FXNAME/><OTHER>1</OTHER></USER><TRACK><USER><NOTE>inner</NOTE></USER></TRACK></BWFXML>\n";
    const steps = [_]struct { []const []const u8, []const u8, []const u8 }{
        .{ &.{ "USER", "FXNAME" }, "Puerta & café <1>", "<FXNAME>Puerta &amp; café &lt;1&gt;</FXNAME>" },
        .{ &.{ "USER", "OTHER" }, "2", "<USER kind=\"x\"><FXNAME/><OTHER>2</OTHER></USER>" },
        .{ &.{ "USER", "CATID" }, "DOORWood", "<OTHER>1</OTHER><CATID>DOORWood</CATID>\n</USER>" },
        .{ &.{ "ASWG", "catId" }, "DOORWood", "</TRACK><ASWG><catId>DOORWood</catId></ASWG>\n</BWFXML>" },
        .{ &.{"NOTE"}, "new", "<NOTE a='>'>new</NOTE>" },
    };
    for (steps) |step| {
        const edited = try set(allocator, source, step[0], step[1]);
        defer allocator.free(edited);
        try std.testing.expect(std.mem.indexOf(u8, edited, step[2]) != null);
        try std.testing.expect(std.mem.indexOf(u8, edited, "<TRACK><USER><NOTE>inner</NOTE></USER></TRACK>") != null);
        try std.testing.expect(std.mem.startsWith(u8, edited, "<?xml version=\"1.0\"?><BWFXML><!-- <USER> -->"));
    }
    try std.testing.expectEqualStrings("keep", (try rawText(source, &.{"NOTE"})).?);
    const unchanged = try replace(allocator, source, &.{ "SPEED", "X" }, "1");
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(source, unchanged);
    const created = try set(allocator, EMPTY, &.{ "USER", "FXNAME" }, "x");
    defer allocator.free(created);
    try std.testing.expect(std.mem.indexOf(u8, created, "<BWFXML>\n<USER><FXNAME>x</FXNAME></USER>\n</BWFXML>") != null);
    for ([_][]const u8{ "", "plain", "<A><B></A>", "<A", "<A><!-- " }) |bad| try std.testing.expectError(error.MalformedXml, set(allocator, bad, &.{"B"}, "x"));
}
