const std = @import("std");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const db = @import("db.zig");
const search = @import("search.zig");
const shared_tags = @import("shared_tags.zig");

/// Two people's catalogs over one shared folder. The core opens one at a time.
const Team = struct {
    fixture: support.Fixture,
    root: []u8,
    clock: i64 = 1_000,

    fn init() !Team {
        var fixture = try support.Fixture.init();
        errdefer fixture.deinit();
        try fixture.tmp.dir.createDirPath(io, "server/caf\u{e9}");
        try support.writeWav(fixture.tmp.dir, "server/rain.wav", 200, 1);
        try support.writeWav(fixture.tmp.dir, "server/door.wav", 200, 2);
        try support.writeWav(fixture.tmp.dir, "server/caf\u{e9}/crowd.wav", 200, 3);
        return .{ .fixture = fixture, .root = try fixture.path("server") };
    }

    fn deinit(self: *Team) void {
        allocator.free(self.root);
        self.fixture.deinit();
    }

    fn become(self: *Team, name: []const u8) !void {
        db.close();
        const path = try self.fixture.path(name);
        defer allocator.free(path);
        try db.open(allocator, path);
        try search.indexFolder(allocator, 7, self.root);
    }

    fn sync(self: *Team) !shared_tags.Report {
        self.clock += 1_000;
        return shared_tags.sync(allocator, io, 7, self.root, self.clock);
    }

    fn tag(path: []const u8, name: []const u8, enabled: bool) !void {
        try db.selectsEdit(&.{@intCast((try db.inspectFile(path)).?.id)}, .tag, name, -1, -1, enabled);
    }

    /// The tags and collections of every file, `path|name` lines in order.
    fn expect(expected: []const u8) !void {
        db.lock();
        defer db.mutex.unlock();
        const stmt = try db.prepareLocked("SELECT group_concat(line,' ') FROM (SELECT f.name||'|'||t.name line FROM user_tags t JOIN user_sources s ON s.id=t.source_id JOIN files f ON f.id=s.file_id UNION ALL SELECT f.name||'|'||m.name||m.start_ms FROM user_collections m JOIN user_sources s ON s.id=m.source_id JOIN files f ON f.id=s.file_id ORDER BY 1)");
        defer _ = db.c.sqlite3_finalize(stmt);
        try std.testing.expectEqual(db.c.SQLITE_ROW, db.c.sqlite3_step(stmt));
        try std.testing.expectEqualStrings(expected, db.columnSlice(stmt, 0));
    }
};

test "members converge on tags, collections and removals" {
    var team = try Team.init();
    defer team.deinit();
    try team.become("ana.sqlite");
    try Team.tag("rain.wav", "wet", true);
    try Team.tag("caf\u{e9}/crowd.wav", "people", true);
    const rain: i32 = @intCast((try db.inspectFile("rain.wav")).?.id);
    try db.selectsEdit(&.{rain}, .collection, "trailer", 10, 90, true);
    try db.selectsEdit(&.{rain}, .favourite, "", -1, -1, true);
    try std.testing.expectEqual(shared_tags.Report{ .sent = 3 }, try team.sync());
    try std.testing.expectEqual(shared_tags.Report{}, try team.sync());

    try team.become("ben.sqlite");
    try Team.tag("rain.wav", "wet", true);
    try Team.tag("door.wav", "wood", true);
    try std.testing.expectEqual(shared_tags.Report{ .members = 1, .received = 2, .sent = 1 }, try team.sync());
    try Team.expect("crowd.wav|people door.wav|wood rain.wav|trailer10 rain.wav|wet");
    try std.testing.expectEqual(0, try support.rawScalar(db.db_path_owned.?, "SELECT COUNT(*) FROM user_sources WHERE favourite=1"));
    try Team.tag("rain.wav", "wet", false);
    try std.testing.expectEqual(shared_tags.Report{ .members = 1, .sent = 1 }, try team.sync());

    // A removal arrives, and tagging again afterwards wins over it.
    try team.become("ana.sqlite");
    try std.testing.expectEqual(shared_tags.Report{ .members = 1, .received = 2 }, try team.sync());
    try Team.expect("crowd.wav|people door.wav|wood rain.wav|trailer10");
    try Team.tag("rain.wav", "wet", true);
    team.clock = 0; // A computer whose clock is behind still counts as later.
    try std.testing.expectEqual(1, (try team.sync()).sent);
    try team.become("ben.sqlite");
    try std.testing.expectEqual(1, (try team.sync()).received);
    try Team.expect("crowd.wav|people door.wav|wood rain.wav|trailer10 rain.wav|wet");
}

test "missing files, moves and removed libraries never remove the team's tags" {
    var team = try Team.init();
    defer team.deinit();
    const dir = team.fixture.tmp.dir;
    try team.become("ana.sqlite");
    try Team.tag("rain.wav", "wet", true);
    try Team.tag("door.wav", "wood", true);
    _ = try team.sync();
    try team.become("ben.sqlite");
    _ = try team.sync();

    // Ben moves one sound; Ana's catalog follows once it scans the library.
    try dir.rename("server/rain.wav", dir, "server/storm.wav", io);
    try search.indexFolder(allocator, 7, team.root);
    try std.testing.expectEqual(1, (try team.sync()).sent);
    try dir.rename("server/door.wav", dir, "elsewhere.wav", io);
    try search.indexFolder(allocator, 7, team.root);
    try std.testing.expectEqual(0, (try team.sync()).sent);
    try dir.rename("elsewhere.wav", dir, "server/door.wav", io);
    try team.become("ana.sqlite");
    try std.testing.expectEqual(0, (try team.sync()).sent);
    try Team.expect("door.wav|wood storm.wav|wet");

    // Removing the library, or starting over, joins again as a new member.
    try db.removeFolder(7);
    try search.indexFolder(allocator, 7, team.root);
    try Team.expect("");
    try std.testing.expectEqual(0, (try team.sync()).sent);
    try Team.expect("door.wav|wood storm.wav|wet");
    try team.become("ben.sqlite");
    _ = try team.sync();
    try Team.expect("door.wav|wood storm.wav|wet");
}

test "damaged, foreign and newer member files change nothing" {
    var team = try Team.init();
    defer team.deinit();
    const dir = team.fixture.tmp.dir;
    try team.become("ana.sqlite");
    try Team.tag("rain.wav", "wet", true);
    _ = try team.sync();
    const file = "server/" ++ shared_tags.FOLDER ++ "/other.json";
    for ([_][]const u8{
        "{\"version\":1,\"entr",
        "{\"version\":1,\"entries\":[{\"path\":\"rain.wav\",\"kind\":7,\"name\":\"x\",\"changed_ms\":1,\"present\":true}]}",
        "{\"version\":1,\"entries\":[{\"path\":\"rain.wav\",\"kind\":1,\"name\":\" \",\"changed_ms\":1,\"present\":true}]}",
        "{\"version\":1,\"entries\":[{\"path\":\"rain.wav\",\"kind\":1,\"name\":\"wet\",\"changed_ms\":-9,\"present\":false}]}",
    }) |bytes| {
        try dir.writeFile(io, .{ .sub_path = file, .data = bytes });
        try std.testing.expectEqual(shared_tags.Report{ .members = 1, .skipped = 1 }, try team.sync());
    }
    try dir.writeFile(io, .{ .sub_path = "server/" ++ shared_tags.FOLDER ++ "/._other.json", .data = "macOS" });
    try dir.writeFile(io, .{ .sub_path = file, .data = "{\"version\":2,\"entries\":{}}" });
    try std.testing.expectError(error.UnsupportedSharedTags, team.sync());
    try Team.expect("rain.wav|wet");
    // An unplugged library is an error, not an empty folder.
    try dir.rename("server", dir, "unplugged", io);
    try std.testing.expectError(error.FileNotFound, team.sync());
    try std.testing.expectError(error.FileNotFound, dir.access(io, "server", .{}));
    try dir.rename("unplugged", dir, "server", io);
}
