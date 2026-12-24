//! Paged and sorted searches through the C API.
const std = @import("std");
const main_c = @import("main_c.zig");
const db = @import("db.zig");
const test_support = @import("test_support.zig");
const allocator = test_support.allocator;
const Fixture = test_support.Fixture;

const PAGE = 100;

/// Pages through a whole list and returns its file IDs.
fn collect(query: [*:0]const u8, options: main_c.WSSearchPage) !std.ArrayList(i32) {
    var ids: std.ArrayList(i32) = .empty;
    errdefer ids.deinit(allocator);
    const rows = try allocator.alloc(main_c.WSResult, PAGE);
    defer allocator.free(rows);
    const handle = main_c.ws_query_create() orelse return error.OutOfMemory;
    defer main_c.ws_query_destroy(handle);
    var page = options;
    while (true) {
        const count = main_c.ws_search_page_v1(handle, query, &page, rows.ptr, PAGE);
        if (count < 0) return error.PageFailed;
        for (rows[0..@intCast(count)]) |row| try ids.append(allocator, row.file_id);
        page.offset += PAGE;
        if (page.offset >= page.total) break;
    }
    try std.testing.expectEqual(ids.items.len, page.total);
    var seen: std.AutoHashMap(i32, void) = .init(allocator);
    defer seen.deinit();
    for (ids.items) |id| try std.testing.expect(!(try seen.getOrPut(id)).found_existing);
    return ids;
}

fn request() main_c.WSSearchPage {
    var page = std.mem.zeroes(main_c.WSSearchPage);
    page.struct_size = @sizeOf(main_c.WSSearchPage);
    page.version = 1;
    page.folder_id = -1;
    return page;
}

test "search pages return every match once in the chosen order" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try db.open(allocator, fixture.db_path);
    // 600 doors in two libraries, a synonym match and an unrelated sound.
    var sql: std.ArrayList(u8) = .empty;
    defer sql.deinit(allocator);
    try sql.appendSlice(allocator, "BEGIN;");
    for (1..601) |i| try sql.print(allocator, "INSERT INTO files(id,folder_id,path,relative_path,name,search_text,duration_ms,mtime_ns,content_hash) VALUES({d},{d},'/l/door {d:0>3}.wav','door {d:0>3}.wav','door {d:0>3}.wav','door {d:0>3} {s}',{d},{d},{d});", .{ i, 1 + i % 2, i, i, i, i, if (i <= 10) "slam" else "", (i * 7) % 601, 1000 - i, i });
    try sql.appendSlice(allocator, "INSERT INTO files(id,folder_id,path,relative_path,name,search_text,duration_ms,mtime_ns,content_hash) VALUES(700,1,'/l/rain.wav','rain.wav','rain.wav','rain',5,5,700);" ++
        "INSERT INTO file_audio_metadata(file_id,sample_rate,limited) VALUES(3,96000,0),(1,48000,0),(2,44100,0);" ++
        "INSERT INTO user_sources(id,file_id,path,file_size,mtime_ns,content_hash,identity_kind,hash_algorithm,favourite) VALUES('a',5,'/l/5',1,1,5,1,1,1),('b',2,'/l/2',1,1,2,1,1,1);COMMIT;");
    try sql.append(allocator, 0);
    try db.execLocked(sql.items[0 .. sql.items.len - 1 :0]);

    // The first page is the ranked list; the rest continues past its 256 rows.
    var relevance = try collect("door", request());
    defer relevance.deinit(allocator);
    try std.testing.expectEqual(600, relevance.items.len);
    const handle = main_c.ws_query_create() orelse return error.OutOfMemory;
    defer main_c.ws_query_destroy(handle);
    const ranked = try allocator.alloc(main_c.WSResult, 100);
    defer allocator.free(ranked);
    try std.testing.expectEqual(100, main_c.ws_search_v2(handle, "door", -1, ranked.ptr, 100, 1));
    for (ranked, relevance.items[0..100]) |row, id| try std.testing.expectEqual(row.file_id, id);

    var page = request();
    page.sort = 2; // Duration; 601 is prime, so every duration is distinct.
    var shortest = try collect("door", page);
    defer shortest.deinit(allocator);
    for (shortest.items, 1..) |id, position| try std.testing.expectEqual(position, @as(usize, @intCast(id)) * 7 % 601);
    page.descending = 1;
    page.folder_id = 1;
    var longest = try collect("door", page);
    defer longest.deinit(allocator);
    try std.testing.expectEqual(300, longest.items.len);
    try std.testing.expectEqual(0, @mod(longest.items[0], 2));

    page = request();
    page.sort = 3;
    var oldest = try collect("", page);
    defer oldest.deinit(allocator);
    try std.testing.expectEqualSlices(i32, &.{ 700, 600, 599 }, oldest.items[0..3]);
    try std.testing.expectEqual(601, oldest.items.len);

    // Unknown sample rates come last in both directions.
    page.sort = 4;
    for ([_]u32{ 0, 1 }, [_][3]i32{ .{ 2, 1, 3 }, .{ 3, 1, 2 } }) |descending, expected| {
        page.descending = descending;
        var rates = try collect("door", page);
        defer rates.deinit(allocator);
        try std.testing.expectEqualSlices(i32, &expected, rates.items[0..3]);
        try std.testing.expectEqual(600, rates.items.len);
    }

    page = request();
    page.scope = 1;
    var favourites = try collect("", page);
    defer favourites.deinit(allocator);
    try std.testing.expectEqualSlices(i32, &.{ 2, 5 }, favourites.items);

    // Exclusions and phrases also apply beyond the ranked list.
    var excluded = try collect("door -slam", request());
    defer excluded.deinit(allocator);
    try std.testing.expectEqual(590, excluded.items.len);

    var row: [1]main_c.WSResult = undefined;
    page = request();
    try std.testing.expectEqual(1, main_c.ws_search_page_v1(handle, "raim", &page, &row, 1));
    try std.testing.expectEqual(1, page.approximate);
    page.sort = 9;
    try std.testing.expectEqual(-1, main_c.ws_search_page_v1(handle, "door", &page, &row, 1));
}
