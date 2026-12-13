const std = @import("std");

pub const QueryBuf = struct {
    buf: [1024]u8 = undefined,
    len: usize = 0,

    pub fn slice(self: *const QueryBuf) []const u8 {
        return self.buf[0..self.len];
    }
    pub fn isEmpty(self: *const QueryBuf) bool {
        return self.len == 0;
    }
};

pub fn isDelimiter(ch: u8) bool {
    return switch (ch) {
        ' ', '\t', '\n', '\r', '-', '_', '.', '/', '\\', '(', ')', '[', ']', '{', '}', ',', ';', ':', '+', '#', '!', '@', '$', '%', '^', '&', '=', '~', '`', '\'', '"', '?', '*', '<', '>' => true,
        else => false,
    };
}

/// Folds one Unicode scalar to match SQLite FTS5 `unicode61 remove_diacritics 1`:
/// ASCII and Latin-1 letters fold case and strip diacritics (including `ñ`/`Ñ`
/// -> `n`); combining diacritical marks (`U+0300..U+036F`) return `null` so
/// composed and decomposed forms match identically.
pub fn foldCodepoint(cp: u21) ?u21 {
    if (cp < 0x80) return std.ascii.toLower(@intCast(cp));
    if (cp >= 0x0300 and cp <= 0x036F) return null;
    return switch (cp) {
        0x00C0...0x00C5, 0x00E0...0x00E5 => 'a',
        0x00C7, 0x00E7 => 'c',
        0x00C8...0x00CB, 0x00E8...0x00EB => 'e',
        0x00CC...0x00CF, 0x00EC...0x00EF => 'i',
        0x00D1, 0x00F1 => 'n',
        0x00D2...0x00D6, 0x00D8, 0x00F2...0x00F6, 0x00F8 => 'o',
        0x00D9...0x00DC, 0x00F9...0x00FC => 'u',
        0x00DD, 0x00FD, 0x00FF => 'y',
        else => cp,
    };
}

fn decodeNextCodepoint(input: []const u8, pos: *usize) ?u21 {
    if (pos.* >= input.len) return null;
    const byte = input[pos.*];
    if (byte < 0x80) {
        pos.* += 1;
        return byte;
    }
    const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
        pos.* += 1;
        return byte;
    };
    if (pos.* + seq_len > input.len) {
        pos.* += 1;
        return byte;
    }
    const cp = std.unicode.utf8Decode(input[pos.*..][0..seq_len]) catch {
        pos.* += 1;
        return byte;
    };
    pos.* += seq_len;
    return cp;
}

pub fn utf8CharCount(input: []const u8) usize {
    var pos: usize = 0;
    var count: usize = 0;
    while (decodeNextCodepoint(input, &pos)) |cp| {
        if (foldCodepoint(cp) != null) count += 1;
    }
    return count;
}

pub fn firstCodepoint(input: []const u8) ?u21 {
    var pos: usize = 0;
    while (decodeNextCodepoint(input, &pos)) |cp| {
        if (foldCodepoint(cp)) |folded| return folded;
    }
    return null;
}

// Match FTS5 `unicode61 remove_diacritics 1` case/diacritic folding and
// punctuation delimiters while keeping valid UTF-8 boundaries on truncation.
pub fn normalize(input: []const u8) QueryBuf {
    var result = QueryBuf{};
    var last_space = true;
    var pos: usize = 0;
    while (decodeNextCodepoint(input, &pos)) |raw_cp| {
        const cp = foldCodepoint(raw_cp) orelse continue;
        if (cp < 0x80 and isDelimiter(@intCast(cp))) {
            if (!last_space and result.len < result.buf.len) {
                result.buf[result.len] = ' ';
                result.len += 1;
                last_space = true;
            }
            continue;
        }
        var enc: [4]u8 = undefined;
        const enc_len = std.unicode.utf8Encode(cp, &enc) catch continue;
        if (result.len + enc_len > result.buf.len) break;
        @memcpy(result.buf[result.len..][0..enc_len], enc[0..enc_len]);
        result.len += enc_len;
        last_space = false;
    }
    if (result.len > 0 and result.buf[result.len - 1] == ' ') result.len -= 1;
    return result;
}

/// Streams folded, delimiter-collapsed UTF-8 bytes of `input` without any
/// fixed buffer ceiling, matching `normalize(input)` byte-for-byte.
pub const NormalizedStream = struct {
    input: []const u8,
    pos: usize = 0,
    last_space: bool = true,
    pending: [4]u8 = undefined,
    pending_pos: usize = 0,
    pending_len: usize = 0,

    pub fn nextByte(self: *NormalizedStream) ?u8 {
        if (self.pending_pos < self.pending_len) {
            const b = self.pending[self.pending_pos];
            self.pending_pos += 1;
            return b;
        }
        while (decodeNextCodepoint(self.input, &self.pos)) |raw_cp| {
            const cp = foldCodepoint(raw_cp) orelse continue;
            if (cp < 0x80 and isDelimiter(@intCast(cp))) {
                if (!self.last_space) {
                    var look = self.pos;
                    var has_more = false;
                    while (decodeNextCodepoint(self.input, &look)) |next_raw| {
                        const next_cp = foldCodepoint(next_raw) orelse continue;
                        if (next_cp < 0x80 and isDelimiter(@intCast(next_cp))) continue;
                        has_more = true;
                        break;
                    }
                    if (has_more) {
                        self.last_space = true;
                        return ' ';
                    }
                    self.pos = self.input.len;
                    return null;
                }
            } else {
                self.last_space = false;
                self.pending_len = std.unicode.utf8Encode(cp, &self.pending) catch continue;
                self.pending_pos = 1;
                return self.pending[0];
            }
        }
        return null;
    }
};

/// Whether `normalized_phrase` (already normalized) occurs in the normalized
/// form of `raw_haystack` starting at a word boundary, with no length limit.
/// Works identically for single-token prefixes and multi-word phrases.
pub fn containsNormalizedPhrase(raw_haystack: []const u8, normalized_phrase: []const u8) bool {
    if (normalized_phrase.len == 0) return true;
    var pos: usize = 0;
    var at_boundary = true;
    while (pos < raw_haystack.len) {
        const start = pos;
        const raw_cp = decodeNextCodepoint(raw_haystack, &pos) orelse break;
        const cp = foldCodepoint(raw_cp) orelse continue;
        if (cp < 0x80 and isDelimiter(@intCast(cp))) {
            at_boundary = true;
            continue;
        }
        if (at_boundary) {
            var enc: [4]u8 = undefined;
            const enc_len = std.unicode.utf8Encode(cp, &enc) catch 0;
            if (enc_len > 0 and enc[0] == normalized_phrase[0]) {
                var stream = NormalizedStream{ .input = raw_haystack[start..], .last_space = true };
                var matched: usize = 0;
                while (matched < normalized_phrase.len) : (matched += 1) {
                    const b = stream.nextByte() orelse break;
                    if (b != normalized_phrase[matched]) break;
                }
                if (matched == normalized_phrase.len) return true;
            }
        }
        at_boundary = false;
    }
    return false;
}

/// Damerau-Levenshtein distance <= 1 over folded Unicode codepoints.
pub fn distanceAtMostOne(a: []const u8, b: []const u8) bool {
    var a_cps: [64]u21 = undefined;
    var b_cps: [64]u21 = undefined;
    const a_len = decodeFoldedCodepoints(a, &a_cps) orelse return std.mem.eql(u8, a, b);
    const b_len = decodeFoldedCodepoints(b, &b_cps) orelse return std.mem.eql(u8, a, b);
    const as = a_cps[0..a_len];
    const bs = b_cps[0..b_len];
    if (std.mem.eql(u21, as, bs)) return true;
    const diff = if (as.len > bs.len) as.len - bs.len else bs.len - as.len;
    if (diff > 1) return false;
    if (as.len == bs.len) {
        var mismatches: [2]usize = undefined;
        var count: usize = 0;
        for (as, bs, 0..) |x, y, i| if (x != y) {
            if (count == 2) return false;
            mismatches[count] = i;
            count += 1;
        };
        return count == 1 or (count == 2 and mismatches[1] == mismatches[0] + 1 and as[mismatches[0]] == bs[mismatches[1]] and as[mismatches[1]] == bs[mismatches[0]]);
    }
    const longer = if (as.len > bs.len) as else bs;
    const shorter = if (as.len > bs.len) bs else as;
    var i: usize = 0;
    var j: usize = 0;
    var skipped = false;
    while (i < longer.len and j < shorter.len) {
        if (longer[i] == shorter[j]) {
            i += 1;
            j += 1;
        } else if (skipped) return false else {
            skipped = true;
            i += 1;
        }
    }
    return true;
}

fn decodeFoldedCodepoints(input: []const u8, out: []u21) ?usize {
    var pos: usize = 0;
    var len: usize = 0;
    while (decodeNextCodepoint(input, &pos)) |raw_cp| {
        const cp = foldCodepoint(raw_cp) orelse continue;
        if (len == out.len) return null;
        out[len] = cp;
        len += 1;
    }
    return len;
}
