const std = @import("std");
const db = @import("db.zig");
const search = @import("search.zig");
const acoustic = @import("acoustic.zig");

pub const Label = struct { family: []const u8, source: bool };

pub const ScoredHit = struct {
    file_id: i32,
    name: []const u8,
    fingerprint_votes: u32,
    fingerprint_score_ppm: u32,
};

pub const QueryScore = struct {
    family_in_top5: bool = false,
    true_positive: usize = 0,
    false_positive: usize = 0,
    eligible_seen: usize = 0,
};

pub const TransformCounts = struct {
    gain_resample: usize = 0,
    trim: usize = 0,
    eq_compress: usize = 0,
    mp3_roundtrip: usize = 0,
    flac_roundtrip: usize = 0,

    fn record(self: *TransformCounts, name: []const u8) void {
        if (std.mem.indexOf(u8, name, "-gain-resample.") != null) self.gain_resample += 1;
        if (std.mem.indexOf(u8, name, "-trim.") != null) self.trim += 1;
        if (std.mem.indexOf(u8, name, "-eq-compress.") != null) self.eq_compress += 1;
        if (std.mem.indexOf(u8, name, "-mp3-roundtrip.") != null) self.mp3_roundtrip += 1;
        if (std.mem.indexOf(u8, name, "-flac-roundtrip.") != null) self.flac_roundtrip += 1;
    }
};

/// Scores one query's search results after excluding the query recording's exact
/// file ID. Independently stored transformed variants (including lossless
/// conversions with identical PCM) remain eligible and occupy the top-5 ranks.
pub fn scoreQueryHits(
    query_file_id: i32,
    query_family: []const u8,
    hits: []const ScoredHit,
    labels: *const std.StringHashMap(Label),
    transforms: ?*TransformCounts,
) QueryScore {
    var score = QueryScore{};
    for (hits) |hit| {
        if (hit.file_id == query_file_id) continue;
        const actual = labels.get(hit.name) orelse continue;
        const eligible_rank = score.eligible_seen;
        score.eligible_seen += 1;
        const same = std.mem.eql(u8, actual.family, query_family);
        if (eligible_rank < 5 and same) {
            score.family_in_top5 = true;
            if (transforms) |counts| counts.record(hit.name);
        }
        if (hit.fingerprint_votes >= 6 and hit.fingerprint_score_ppm >= 120_000) {
            if (same) score.true_positive += 1 else score.false_positive += 1;
        }
    }
    return score;
}

pub fn main(init: std.process.Init) !void {
    const allocator = std.heap.c_allocator;
    var args = std.process.Args.Iterator.init(init.minimal.args);
    _ = args.skip();
    const audio_dir = args.next() orelse return usage();
    const labels_path = args.next() orelse return usage();
    if (args.next() != null) return usage();
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, labels_path, allocator, .limited(4 * 1024 * 1024));
    defer allocator.free(bytes);
    var labels = std.StringHashMap(Label).init(allocator);
    defer labels.deinit();
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r\t");
        if (line.len == 0 or line[0] == '#') continue;
        var fields = std.mem.splitScalar(u8, line, '\t');
        const name = fields.next() orelse return error.MalformedLabels;
        const family = fields.next() orelse return error.MalformedLabels;
        const source = fields.next() orelse return error.MalformedLabels;
        if (fields.next() != null) return error.MalformedLabels;
        try labels.put(name, .{ .family = family, .source = std.mem.eql(u8, source, "1") });
    }
    const database_path = try std.fmt.allocPrint(allocator, "{s}/.acoustic-acceptance.sqlite", .{std.fs.path.dirname(labels_path) orelse "."});
    defer allocator.free(database_path);
    std.Io.Dir.cwd().deleteFile(io, database_path) catch {};
    try db.open(allocator, database_path);
    defer db.close();
    try search.indexFolder(allocator, 1, audio_dir);
    const indexed = try acoustic.indexPending(allocator, 1, 0);
    if (indexed.successful + indexed.failed != labels.count() or indexed.failed != 0) return error.IncompleteAcousticIndex;

    var queries: usize = 0;
    var recalled: usize = 0;
    var true_positive: usize = 0;
    var false_positive: usize = 0;
    var transforms = TransformCounts{};
    var hits: std.ArrayList(ScoredHit) = .empty;
    defer hits.deinit(allocator);
    var iterator = labels.iterator();
    while (iterator.next()) |entry| {
        if (!entry.value_ptr.source) continue;
        const inspected = (try db.inspectFile(entry.key_ptr.*)) orelse return error.QueryFileNotIndexed;
        const query_file_id: i32 = @intCast(inspected.id);
        queries += 1;
        const source_path = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ audio_dir, entry.key_ptr.* });
        defer allocator.free(source_path);
        const results = try acoustic.searchPath(allocator, source_path, 1, 100);
        defer allocator.free(results);
        hits.clearRetainingCapacity();
        for (results) |result| {
            try hits.append(allocator, .{
                .file_id = result.candidate.file_id,
                .name = std.mem.sliceTo(&result.candidate.name, 0),
                .fingerprint_votes = result.fingerprint_votes,
                .fingerprint_score_ppm = result.fingerprint_score_ppm,
            });
        }
        const q = scoreQueryHits(query_file_id, entry.value_ptr.family, hits.items, &labels, &transforms);
        if (q.family_in_top5) recalled += 1;
        true_positive += q.true_positive;
        false_positive += q.false_positive;
    }
    if (queries == 0) return error.NoQueries;
    const recall = @as(f64, @floatFromInt(recalled)) / @as(f64, @floatFromInt(queries));
    const precision = if (true_positive + false_positive == 0) 0 else @as(f64, @floatFromInt(true_positive)) / @as(f64, @floatFromInt(true_positive + false_positive));
    std.debug.print(
        "acoustic acceptance: files={d} queries={d} tp={d} fp={d} precision={d:.3} source_family_recall@5={d:.3} transforms(gain={d} trim={d} eq={d} mp3={d} flac={d})\n",
        .{
            labels.count(),
            queries,
            true_positive,
            false_positive,
            precision,
            recall,
            transforms.gain_resample,
            transforms.trim,
            transforms.eq_compress,
            transforms.mp3_roundtrip,
            transforms.flac_roundtrip,
        },
    );
    if (precision < 0.99 or recall < 0.90) return error.AcousticAcceptanceFailed;
}

fn usage() error{InvalidArguments} {
    std.debug.print("usage: zig build acoustic-acceptance -- AUDIO_DIR LABELS_TSV\n", .{});
    return error.InvalidArguments;
}

test "acoustic acceptance scoring excludes query recording and promotes sixth-place variant into top 5" {
    const allocator = std.testing.allocator;
    var labels = std.StringHashMap(Label).init(allocator);
    defer labels.deinit();
    try labels.put("f1-source.wav", .{ .family = "dog", .source = true });
    try labels.put("f1-flac-roundtrip.wav", .{ .family = "dog", .source = false });
    try labels.put("other-1.wav", .{ .family = "cat", .source = false });
    try labels.put("other-2.wav", .{ .family = "rain", .source = false });
    try labels.put("other-3.wav", .{ .family = "wind", .source = false });
    try labels.put("other-4.wav", .{ .family = "door", .source = false });

    // Self-only result yields zero family recall and zero true positives.
    const self_only = [_]ScoredHit{
        .{ .file_id = 10, .name = "f1-source.wav", .fingerprint_votes = 40, .fingerprint_score_ppm = 1_000_000 },
    };
    const self_score = scoreQueryHits(10, "dog", &self_only, &labels, null);
    try std.testing.expect(!self_score.family_in_top5);
    try std.testing.expectEqual(@as(usize, 0), self_score.true_positive);
    try std.testing.expectEqual(@as(usize, 0), self_score.false_positive);

    // Wrong-family high-confidence hit hurts precision; valid variant in 6th
    // raw slot (after self-hit) enters the top-5 eligible results.
    const promoted = [_]ScoredHit{
        .{ .file_id = 10, .name = "f1-source.wav", .fingerprint_votes = 40, .fingerprint_score_ppm = 1_000_000 },
        .{ .file_id = 21, .name = "other-1.wav", .fingerprint_votes = 8, .fingerprint_score_ppm = 200_000 },
        .{ .file_id = 22, .name = "other-2.wav", .fingerprint_votes = 3, .fingerprint_score_ppm = 40_000 },
        .{ .file_id = 23, .name = "other-3.wav", .fingerprint_votes = 3, .fingerprint_score_ppm = 40_000 },
        .{ .file_id = 24, .name = "other-4.wav", .fingerprint_votes = 3, .fingerprint_score_ppm = 40_000 },
        .{ .file_id = 11, .name = "f1-flac-roundtrip.wav", .fingerprint_votes = 35, .fingerprint_score_ppm = 990_000 },
    };
    var transforms = TransformCounts{};
    const promoted_score = scoreQueryHits(10, "dog", &promoted, &labels, &transforms);
    try std.testing.expect(promoted_score.family_in_top5);
    try std.testing.expectEqual(@as(usize, 1), promoted_score.true_positive);
    try std.testing.expectEqual(@as(usize, 1), promoted_score.false_positive);
    try std.testing.expectEqual(@as(usize, 1), transforms.flac_roundtrip);
}
