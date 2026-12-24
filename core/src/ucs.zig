const std = @import("std");

pub const version = "8.2.1";
/// `CatID<tab>CATEGORY<tab>SUBCATEGORY` lines.
pub const table: [:0]const u8 = @embedFile("data/ucs-8.2.1.tsv");
pub const Entry = struct { id: []const u8, category: []const u8, subcategory: []const u8 };
pub const entries: [753]Entry = blk: {
    @setEvalBranchQuota(100_000);
    var result: [753]Entry = undefined;
    var lines = std.mem.tokenizeScalar(u8, table, '\n');
    var i: usize = 0;
    while (lines.next()) |line| : (i += 1) {
        var fields = std.mem.splitScalar(u8, line, '\t');
        result[i] = .{ .id = fields.next().?, .category = fields.next().?, .subcategory = fields.next().? };
    }
    if (i != result.len) @compileError("Unexpected UCS taxonomy size");
    break :blk result;
};

/// Exact known CatIDs only. Case and filenames are preserved in the catalog.
pub fn lookup(id: []const u8) ?u32 {
    for (entries, 0..) |entry, i| if (std.mem.eql(u8, entry.id, id)) return @intCast(i);
    return null;
}

/// Case-insensitive CatID lookup for explicit user `cat:` filters.
pub fn lookupIgnoreCase(id: []const u8) ?u32 {
    for (entries, 0..) |entry, i| if (std.ascii.eqlIgnoreCase(entry.id, id)) return @intCast(i);
    return null;
}

/// Filename prefixes match CatIDs case-insensitively (`AIRBLOW_`, `airblow_`)
/// except bare all-caps IDs such as TEST, MIX or RAIN, which are ordinary words
/// in filenames and so must keep their exact case.
pub fn fromFilename(name: []const u8) ?u32 {
    const end = std.mem.indexOfScalar(u8, name, '_') orelse return null;
    // UCS permits a user category after '-' before the first underscore.
    const prefix = name[0..end];
    const id = prefix[0 .. std.mem.indexOfScalar(u8, prefix, '-') orelse prefix.len];
    if (lookup(id)) |index| return index;
    const index = lookupIgnoreCase(id) orelse return null;
    return if (hasLower(entries[index].id)) index else null;
}

fn hasLower(text: []const u8) bool {
    for (text) |ch| if (std.ascii.isLower(ch)) return true;
    return false;
}

test "known UCS IDs and user categories never classify unknown names" {
    try std.testing.expectEqual(lookup("AIRBlow"), fromFilename("AIRBlow-Soft_café.wav"));
    try std.testing.expect(lookup("WOODHndl") != null);
    try std.testing.expect(fromFilename("AIR_unknown.wav") == null);
    try std.testing.expect(fromFilename("AIRBlow.wav") == null);
    try std.testing.expect(lookup("airblow") == null);
    try std.testing.expectEqual(lookup("AIRBlow"), lookupIgnoreCase("airblow"));
    try std.testing.expectEqual(lookup("AIRBlow"), lookupIgnoreCase("AIRBLOW"));
    try std.testing.expect(lookupIgnoreCase("unknown") == null);
    try std.testing.expectEqual(lookup("AIRBlow"), fromFilename("AIRBLOW_wind.wav"));
    try std.testing.expectEqual(lookup("AIRBlow"), fromFilename("airblow-soft_wind.wav"));
    try std.testing.expectEqual(lookup("TEST"), fromFilename("TEST_tone.wav"));
    for ([_][]const u8{ "test_kick.wav", "mix_final.wav", "rain_heavy.wav", "Wind_gust.wav" }) |name| {
        try std.testing.expect(fromFilename(name) == null);
    }
}
