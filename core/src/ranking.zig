const std = @import("std");

pub const REVISION = "ws-ranking-calibration-v3";
pub const SCALE: u64 = 1_000_000_000;

/// Conservative identity confidence. Vote support gates a high raw coverage
/// score so short/repetitive clips cannot dominate from a few coincidences.
pub fn fingerprintConfidence(score_ppm: u32, votes: u32) u64 {
    if (votes < 3 or score_ppm < 30_000) return 0;
    const vote_factor: u64 = @min(@as(u64, 1_000_000), @as(u64, votes) * 100_000);
    return @as(u64, score_ppm) * vote_factor / 1_000;
}

/// Piecewise CLAP cosine calibration derived from the held-out opaque-name
/// acceptance set. Below 0.05 is treated as unsupported similarity; 0.45 and
/// above saturates. Keeping this integer-valued makes ties portable.
pub fn semanticConfidence(cosine: f32) u64 {
    if (!std.math.isFinite(cosine) or cosine <= 0.05) return 0;
    if (cosine >= 0.45) return SCALE;
    const scaled = (@as(f64, cosine) - 0.05) / 0.40;
    return @intFromFloat(scaled * SCALE);
}

/// Soft proximity bonus for multi-word queries within the same match tier:
/// +2 when the query appears as a contiguous phrase at a word boundary,
/// +1 when all query tokens cluster within `token_count + 2` words, else 0.
pub fn proximityBonus(query_norm: []const u8, name_norm: []const u8, text_norm: []const u8) i8 {
    var tokens: [8][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.tokenizeScalar(u8, query_norm, ' ');
    while (it.next()) |tok| {
        if (count == tokens.len) break;
        tokens[count] = tok;
        count += 1;
    }
    if (count < 2) return 0;
    if (containsPhraseBoundary(name_norm, query_norm) or containsPhraseBoundary(text_norm, query_norm)) return 2;
    if (tokensClustered(tokens[0..count], name_norm) or tokensClustered(tokens[0..count], text_norm)) return 1;
    return 0;
}

/// Soft natural-language duration preference (English & Spanish) when no
/// explicit `<`/`>` duration filter is active. Unknown duration (`<= 0`) is
/// strictly neutral.
pub fn durationIntentBonus(query_norm: []const u8, duration_ms: i32, has_explicit_filter: bool) i8 {
    if (has_explicit_filter or duration_ms <= 0) return 0;
    var want_short = false;
    var want_long = false;
    var it = std.mem.tokenizeScalar(u8, query_norm, ' ');
    while (it.next()) |tok| {
        if (isShortModifier(tok)) want_short = true;
        if (isLongModifier(tok)) want_long = true;
    }
    if (want_short == want_long) return 0;
    if (want_short) {
        if (duration_ms <= 3_000) return 1;
        if (duration_ms >= 10_000) return -1;
        return 0;
    }
    if (duration_ms >= 5_000) return 1;
    if (duration_ms <= 1_500) return -1;
    return 0;
}

fn isShortModifier(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "short") or std.mem.eql(u8, tok, "brief") or std.mem.eql(u8, tok, "quick") or
        std.mem.eql(u8, tok, "corto") or std.mem.eql(u8, tok, "corta") or std.mem.eql(u8, tok, "breve");
}

fn isLongModifier(tok: []const u8) bool {
    return std.mem.eql(u8, tok, "long") or std.mem.eql(u8, tok, "extended") or std.mem.eql(u8, tok, "sustained") or
        std.mem.eql(u8, tok, "largo") or std.mem.eql(u8, tok, "larga") or std.mem.eql(u8, tok, "extendido") or std.mem.eql(u8, tok, "sostenido");
}

fn containsPhraseBoundary(haystack: []const u8, needle: []const u8) bool {
    var start: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, start, needle)) |idx| {
        if (idx == 0 or haystack[idx - 1] == ' ') return true;
        start = idx + 1;
    }
    return false;
}

fn tokensClustered(tokens: []const []const u8, haystack: []const u8) bool {
    const max_span = tokens.len + 2;
    var last_pos: [8]?usize = @splat(null);
    var seen_count: usize = 0;
    var word_index: usize = 0;
    var words = std.mem.tokenizeScalar(u8, haystack, ' ');
    while (words.next()) |word| : (word_index += 1) {
        for (tokens, 0..) |tok, i| {
            if (std.mem.startsWith(u8, word, tok)) {
                if (last_pos[i] == null) seen_count += 1;
                last_pos[i] = word_index;
            }
        }
        if (seen_count == tokens.len) {
            var lo: usize = std.math.maxInt(usize);
            var hi: usize = 0;
            for (last_pos[0..tokens.len]) |p| {
                const v = p.?;
                if (v < lo) lo = v;
                if (v > hi) hi = v;
            }
            if (hi - lo < max_span) return true;
        }
    }
    return false;
}

test "confidence calibration is monotonic and vote gated" {
    try std.testing.expectEqual(@as(u64, 0), fingerprintConfidence(900_000, 2));
    try std.testing.expect(fingerprintConfidence(200_000, 10) > fingerprintConfidence(100_000, 10));
    try std.testing.expectEqual(@as(u64, 0), semanticConfidence(0.01));
    try std.testing.expect(semanticConfidence(0.3) > semanticConfidence(0.2));
    try std.testing.expectEqual(SCALE, semanticConfidence(0.8));
    // Soft proximity and duration intent signals.
    try std.testing.expectEqual(@as(i8, 2), proximityBonus("heavy door slam", "", "sfx heavy door slam close"));
    try std.testing.expectEqual(@as(i8, 1), proximityBonus("heavy door slam", "", "heavy oak door loud slam"));
    try std.testing.expectEqual(@as(i8, 0), proximityBonus("heavy door slam", "", "heavy a b c d e door f g h slam"));
    try std.testing.expectEqual(@as(i8, 1), durationIntentBonus("short metal click", 400, false));
    try std.testing.expectEqual(@as(i8, -1), durationIntentBonus("corto clic metal", 15_000, false));
    try std.testing.expectEqual(@as(i8, 0), durationIntentBonus("short metal click", 0, false));
    try std.testing.expectEqual(@as(i8, 0), durationIntentBonus("short metal click", 400, true));
}
