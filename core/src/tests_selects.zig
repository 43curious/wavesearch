//! Selects tests, split from tests.zig.
const std = @import("std");
const db = @import("db.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const abi_c = @import("c");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const Fixture = support.Fixture;
const writeWav = support.writeWav;
const openFixture = support.openFixture;
const rawExec = support.rawExec;
const rawScalar = support.rawScalar;

test "portable selects round trip moves missing references ranges and conflict merges" {
    const selects = @import("selects.zig");
    var first = try Fixture.init();
    defer first.deinit();
    try writeWav(first.tmp.dir, "one.wav", 8000, 1);
    try writeWav(first.tmp.dir, "two.wav", 8000, 2);
    try openFixture(&first);
    try search.indexFolderWithOptions(allocator, 1, first.root, .{ .deep = true });
    const one = (try db.inspectFile("one.wav")).?;
    const two = (try db.inspectFile("two.wav")).?;
    try db.selectsEdit(&.{@intCast(one.id)}, .favourite, "", -1, -1, true);
    try db.selectsEdit(&.{@intCast(one.id)}, .tag, "lluvia 東京", -1, -1, true);
    try db.selectsEdit(&.{@intCast(one.id)}, .collection, "Proyecto café", 100, 500, true);
    try db.selectsEdit(&.{@intCast(two.id)}, .tag, "missing reference", -1, -1, true);
    const before = try db.selectsExport(allocator);
    defer allocator.free(before);
    const merge = try db.selectsImport(allocator, before);
    try std.testing.expectEqual(@as(u32, 2), merge.merged);
    try std.testing.expectEqual(@as(u32, 0), merge.imported);
    // A batch applies to every file or, when one is missing, to none.
    const both = [_]i32{ @intCast(one.id), @intCast(two.id) };
    const count_tags = "SELECT COUNT(*) FROM user_tags WHERE name='both'";
    try std.testing.expectError(error.SelectsFileMissing, db.selectsEdit(&.{ both[0], 9999 }, .tag, "both", -1, -1, true));
    try std.testing.expectEqual(0, try rawScalar(first.db_path, count_tags));
    try db.selectsEdit(&both, .tag, "both", -1, -1, true);
    try std.testing.expectEqual(2, try rawScalar(first.db_path, count_tags));
    try db.selectsEdit(&both, .tag, "both", -1, -1, false);
    try std.testing.expectEqual(0, try rawScalar(first.db_path, count_tags));
    try std.testing.expectError(error.InvalidSelectsRange, db.selectsEdit(&.{@intCast(one.id)}, .collection, "Bad", 100, 90, true));
    try std.testing.expectError(error.InvalidSelectsName, db.selectsEdit(&.{@intCast(one.id)}, .tag, "", -1, -1, true));
    try first.tmp.dir.rename("one.wav", first.tmp.dir, "moved.wav", io);
    try first.tmp.dir.deleteFile(io, "two.wav");
    try search.indexFolderWithOptions(allocator, 1, first.root, .{ .deep = true });
    try std.testing.expectEqual(one.id, (try db.inspectFile("moved.wav")).?.id);
    const portable = try db.selectsExport(allocator);
    defer allocator.free(portable);
    var parsed = try std.json.parseFromSlice(selects.Document, allocator, portable, .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.sources.len);
    var missing_id: []const u8 = undefined;
    for (parsed.value.sources) |source| {
        if (source.file_id == null) {
            missing_id = source.id.?;
            try std.testing.expect(std.mem.endsWith(u8, source.path, "two.wav"));
            try std.testing.expect(source.sha256 != null);
        } else {
            try std.testing.expect(std.mem.endsWith(u8, source.path, "moved.wav"));
            try std.testing.expect(source.favourite);
            try std.testing.expectEqualStrings("lluvia 東京", source.tags[0]);
            try std.testing.expectEqual(@as(?i64, 100), source.collections[0].start_ms);
        }
    }
    db.close();
    var second = try Fixture.init();
    defer second.deinit();
    try writeWav(second.tmp.dir, "relocated.wav", 8000, 1);
    try openFixture(&second);
    try search.indexFolderWithOptions(allocator, 9, second.root, .{ .deep = true });
    const imported = try db.selectsImport(allocator, portable);
    try std.testing.expectEqual(@as(u32, 2), imported.imported);
    try std.testing.expectEqual(@as(u32, 1), imported.unresolved);
    const rows = try db.selectsList(allocator, .tag, "lluvia 東京", null, 0, 20);
    defer allocator.free(rows);
    try std.testing.expectEqual(@as(usize, 1), rows.len);
    try std.testing.expectEqual(@as(i32, 9), rows[0].folder_id);
    const empty = try db.selectsList(allocator, .tag, "lluvia 東京", 8, 0, 20);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    // Explicit relink unions annotations onto an already annotated source.
    try db.selectsRelink(allocator, missing_id, rows[0].file_id);
    const after = try db.selectsExport(allocator);
    defer allocator.free(after);
    var final = try std.json.parseFromSlice(selects.Document, allocator, after, .{});
    defer final.deinit();
    try std.testing.expectEqual(@as(usize, 1), final.value.sources.len);
    try std.testing.expectEqual(@as(usize, 2), final.value.sources[0].tags.len);
    // A colliding portable ID with different unresolved media preserves both.
    var conflicting = final.value.sources[0];
    conflicting.path = "/unavailable/別.wav";
    conflicting.file_id = rows[0].file_id; // Never trusted on import.
    conflicting.sha256 = null;
    conflicting.content_hash = 123;
    conflicting.tags = &.{"conflict kept"};
    const conflict_json = try std.json.Stringify.valueAlloc(allocator, selects.Document{ .version = 1, .sources = &.{conflicting} }, .{});
    defer allocator.free(conflict_json);
    const conflict = try db.selectsImport(allocator, conflict_json);
    try std.testing.expectEqual(@as(u32, 1), conflict.conflicts);
    try std.testing.expectEqual(@as(u32, 1), conflict.imported);
    try std.testing.expectEqual(@as(u32, 1), conflict.unresolved);
    const repeated = try db.selectsImport(allocator, conflict_json);
    try std.testing.expectEqual(@as(u32, 0), repeated.imported);
    try std.testing.expectEqual(@as(u32, 1), repeated.merged);
    const snapshot = try db.selectsExport(allocator);
    defer allocator.free(snapshot);
    try std.testing.expectError(error.UnsupportedSelectsVersion, db.selectsImport(allocator, "{\"version\":2,\"sources\":[]}"));
    try std.testing.expectError(error.InvalidNumber, db.selectsImport(allocator, "{\"version\":1.0,\"sources\":[]}"));
    try std.testing.expectError(error.InvalidSelectsRange, db.selectsImport(allocator, "{\"version\":1,\"sources\":[{\"path\":\"/x\",\"collections\":[{\"name\":\"bad\",\"end_ms\":-1}]}]}"));
    try std.testing.expectError(error.InvalidSelectsName, db.selectsImport(allocator, "{\"version\":1,\"sources\":[{\"path\":\"/x\",\"tags\":[\"\"]}]}"));
    const unchanged = try db.selectsExport(allocator);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(snapshot, unchanged);
    const backup = try second.path("selects-backup.sqlite");
    defer allocator.free(backup);
    try db.backup.backupTo(backup);
    try db.selectsEdit(&.{rows[0].file_id}, .favourite, "", -1, -1, false);
    try db.backup.restoreFrom(backup);
    const restored = try db.selectsExport(allocator);
    defer allocator.free(restored);
    try std.testing.expectEqualStrings(snapshot, restored);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "renaming annotations merges exact duplicates and retains unresolved references and ranges" {
    const selects = @import("selects.zig");
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "sound.wav", 8000, 2);
    try openFixture(&fixture);
    try search.indexFolder(allocator, 1, fixture.root);
    const file = (try db.inspectFile("sound.wav")).?;
    const id: i32 = @intCast(file.id);
    try db.selectsEdit(&.{id}, .favourite, "", -1, -1, true);
    for ([_][]const u8{ "Old 雨", "New 東京", "café", "cafe\u{301}" }) |name| try db.selectsEdit(&.{id}, .tag, name, -1, -1, true);
    try db.selectsEdit(&.{id}, .collection, "Old", -1, -1, true);
    try db.selectsEdit(&.{id}, .collection, "Old", 100, 500, true);
    try db.selectsEdit(&.{id}, .collection, "New", 100, 500, true);
    try db.selectsEdit(&.{id}, .collection, "New", 200, 600, true);
    _ = try db.selectsImport(allocator, "{\"version\":1,\"sources\":[{\"path\":\"/missing/rain.wav\",\"favourite\":true,\"tags\":[\"Old 雨\"],\"collections\":[{\"name\":\"Old\",\"start_ms\":10,\"end_ms\":20}]}]}");
    const before = try db.selectsExport(allocator);
    defer allocator.free(before);
    var original = try std.json.parseFromSlice(selects.Document, allocator, before, .{});
    defer original.deinit();
    try std.testing.expect(main_c.ws_capabilities() & abi_c.WS_CAP_SELECTS_RENAME != 0);
    try std.testing.expect(main_c.ws_capabilities() & abi_c.WS_CAP_HOST_AUDIO != 0);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_rename_v1(abi_c.WS_SELECTS_TAG, "Old 雨", "New 東京"));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_rename_v1(abi_c.WS_SELECTS_COLLECTION, "Old", "New"));
    try db.selectsRename(.tag, "café", "Only NFC");
    const after = try db.selectsExport(allocator);
    defer allocator.free(after);
    var document = try std.json.parseFromSlice(selects.Document, allocator, after, .{});
    defer document.deinit();
    try std.testing.expectEqual(@as(usize, 2), document.value.sources.len);
    for (document.value.sources) |source| {
        try std.testing.expect(source.favourite);
        var retained_id = false;
        for (original.value.sources) |old| if (std.mem.eql(u8, source.id.?, old.id.?)) {
            retained_id = true;
            try std.testing.expectEqualStrings(old.path, source.path);
            try std.testing.expectEqual(old.file_id, source.file_id);
            try std.testing.expectEqual(old.content_hash, source.content_hash);
        };
        try std.testing.expect(retained_id);
        if (source.file_id != null) {
            try std.testing.expectEqual(@as(usize, 3), source.tags.len);
            try std.testing.expectEqualStrings("New 東京", source.tags[0]);
            try std.testing.expectEqualStrings("Only NFC", source.tags[1]);
            try std.testing.expectEqualStrings("cafe\u{301}", source.tags[2]);
            try std.testing.expectEqual(@as(usize, 3), source.collections.len);
            try std.testing.expectEqual(@as(?i64, null), source.collections[0].start_ms);
            try std.testing.expectEqual(@as(?i64, 100), source.collections[1].start_ms);
            try std.testing.expectEqual(@as(?i64, 500), source.collections[1].end_ms);
            try std.testing.expectEqual(@as(?i64, 200), source.collections[2].start_ms);
            try std.testing.expectEqual(@as(?i64, 600), source.collections[2].end_ms);
        } else {
            try std.testing.expectEqual(@as(usize, 1), source.tags.len);
            try std.testing.expectEqualStrings("New 東京", source.tags[0]);
            try std.testing.expectEqual(@as(?i64, 10), source.collections[0].start_ms);
            try std.testing.expectEqual(@as(?i64, 20), source.collections[0].end_ms);
        }
        for (source.collections) |member| try std.testing.expectEqualStrings("New", member.name);
    }
    // Invalid edits and a failure between insertion/deletion must leave all data intact.
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_rename_v1(0, "New", "Other"));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_rename_v1(99, "New", "Other"));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_rename_v1(1, null, "Other"));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_rename_v1(1, "New 東京", ""));
    try std.testing.expectError(error.InvalidSelectsName, db.selectsRename(.tag, "New 東京", "a\x00b"));
    try db.selectsRename(.tag, "New 東京", "New 東京");
    try db.selectsRename(.tag, "absent", "unused");
    try rawExec(fixture.db_path, "CREATE TRIGGER fail_rename BEFORE DELETE ON user_tags BEGIN SELECT RAISE(ABORT,'fixture'); END;");
    try std.testing.expectError(error.SelectsReadFailed, db.selectsRename(.tag, "New 東京", "Rollback"));
    try rawExec(fixture.db_path, "DROP TRIGGER fail_rename;");
    const unchanged = try db.selectsExport(allocator);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(after, unchanged);
    try std.testing.expectEqual(file.id, (try db.inspectFile("sound.wav")).?.id);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "longer annotation names roll back when the portable document budget would be exceeded" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    // Each source fits export accounting, but replacing its one-byte tag by 128
    // bytes would push the whole document over 16 MiB without adding any rows.
    try rawExec(fixture.db_path, "WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<4096) INSERT INTO user_sources(id,path) SELECT printf('%032x',i),printf('%03488d',i) FROM n; INSERT INTO user_tags SELECT id,'a' FROM user_sources;");
    const before = try db.selectsExport(allocator);
    defer allocator.free(before);
    const name: [128]u8 = @splat('x');
    try std.testing.expectError(error.SelectsLimit, db.selectsRename(.tag, "a", &name));
    const after = try db.selectsExport(allocator);
    defer allocator.free(after);
    try std.testing.expectEqualStrings(before, after);
}

test "removing saved references clears only their annotations and retains legacy seeding" {
    const selects = @import("selects.zig");
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "kept.wav", 8000, 3);
    try openFixture(&fixture);
    try search.indexFolder(allocator, 1, fixture.root);
    const original = (try db.inspectFile("kept.wav")).?;
    const path = try fixture.path("kept.wav");
    defer allocator.free(path);
    const seed = try std.json.Stringify.valueAlloc(allocator, &[_][]const u8{ path, "/missing/café.wav", "/missing/retained.wav" }, .{});
    defer allocator.free(seed);
    try db.selectsSeed(allocator, seed);
    try db.selectsEdit(&.{@intCast(original.id)}, .tag, "雨 café", -1, -1, true);
    try db.selectsEdit(&.{@intCast(original.id)}, .collection, "Proyecto", 100, 500, true);
    const before = try db.selectsExport(allocator);
    defer allocator.free(before);
    var parsed = try std.json.parseFromSlice(selects.Document, allocator, before, .{});
    defer parsed.deinit();
    try std.testing.expect(main_c.ws_capabilities() & abi_c.WS_CAP_SELECTS_REMOVE != 0);
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_remove_reference_v1(null));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_remove_reference_v1("bad"));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_remove_reference_v1("00000000000000000000000000000000"));
    const unchanged = try db.selectsExport(allocator);
    defer allocator.free(unchanged);
    try std.testing.expectEqualStrings(before, unchanged);
    for (parsed.value.sources) |source| {
        if (std.mem.endsWith(u8, source.path, "retained.wav")) continue;
        const id = try allocator.dupeSentinel(u8, source.id.?, 0);
        defer allocator.free(id);
        try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_remove_reference_v1(id));
        try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_remove_reference_v1(id));
    }
    try std.testing.expectEqual(original.id, (try db.inspectFile("kept.wav")).?.id);
    try std.testing.expectEqual(@as(c_int, 1), try db.countForFolder(1));
    var metadata = std.mem.zeroes(main_c.WSFileMetadata);
    metadata.struct_size = @sizeOf(main_c.WSFileMetadata);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_file_metadata_v1(@intCast(original.id), &metadata));
    const empty = try db.selectsList(allocator, .collection, "Proyecto", null, 0, 10);
    defer allocator.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    // Reopening/seeding must not resurrect deliberately discarded favourites.
    db.close();
    try openFixture(&fixture);
    try db.selectsSeed(allocator, seed);
    const after = try db.selectsExport(allocator);
    defer allocator.free(after);
    var remaining = try std.json.parseFromSlice(selects.Document, allocator, after, .{});
    defer remaining.deinit();
    try std.testing.expectEqual(@as(usize, 1), remaining.value.sources.len);
    try std.testing.expectEqualStrings("/missing/retained.wav", remaining.value.sources[0].path);
    try std.testing.expect(remaining.value.sources[0].favourite);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "schema 17 selects migration seeds legacy favourites once and checks the C contract" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "source.wav", 8000, 3);
    try openFixture(&fixture);
    try search.indexFolder(allocator, 1, fixture.root);
    const original = (try db.inspectFile("source.wav")).?;
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ "PRAGMA user_version=17;");
    try openFixture(&fixture);
    try std.testing.expectEqual(original.id, (try db.inspectFile("source.wav")).?.id);
    const path = try fixture.path("source.wav");
    defer allocator.free(path);
    const seed = try std.json.Stringify.valueAlloc(allocator, &[_][]const u8{ path, "/missing/café 東京.wav" }, .{});
    defer allocator.free(seed);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_seed_favourites_v1(seed.ptr, seed.len));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_seed_favourites_v1("[]", 2));
    const json = main_c.ws_selects_export_v1() orelse return error.ExportFailed;
    defer main_c.ws_selects_json_free_v1(json);
    var parsed = try std.json.parseFromSlice(@import("selects.zig").Document, allocator, std.mem.span(json), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(usize, 2), parsed.value.sources.len);
    for (parsed.value.sources) |source| try std.testing.expect(source.favourite);
    var large = extern struct { report: main_c.WSSelectsImportReport, tail: u64 }{ .report = std.mem.zeroes(main_c.WSSelectsImportReport), .tail = 0x12345678 };
    large.report.struct_size = @sizeOf(@TypeOf(large));
    try std.testing.expectEqual(@as(c_int, -1), main_c.ws_selects_import_v1("{}", 2, &large.report));
    try std.testing.expectEqual(@as(u32, 0), large.report.version);
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_import_v1(json, std.mem.len(json), &large.report));
    try std.testing.expectEqual(@as(u32, 2), large.report.merged);
    try std.testing.expectEqual(@as(u64, 0x12345678), large.tail);
    try std.testing.expectEqual(@sizeOf(abi_c.WSSelectsImportReport), @sizeOf(main_c.WSSelectsImportReport));
    const request = main_c.ws_query_create() orelse return error.OutOfMemory;
    defer main_c.ws_query_destroy(request);
    var rows: [2]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_selects_list_v1(request, 0, null, -1, 0, &rows, 2));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_selects_list_v1(request, 0, null, -1, rows[0].file_id, &rows, 2));
    main_c.ws_query_cancel(request);
    try std.testing.expectEqual(@as(c_int, -2), main_c.ws_selects_list_v1(request, 0, null, -1, 0, &rows, 2));
    db.close();
    try std.testing.expect(std.mem.indexOf(u8, std.mem.span(json), "café") != null);
}

test "tag: filters require every named user tag in lexical, filter-only and hybrid search" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "rain_soft.wav", 8000, 1);
    try writeWav(fixture.tmp.dir, "rain_hard.wav", 8000, 1);
    try writeWav(fixture.tmp.dir, "door.wav", 8000, 1);
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{});
    const soft = (try db.inspectFile("rain_soft.wav")).?;
    const hard = (try db.inspectFile("rain_hard.wav")).?;
    const door = (try db.inspectFile("door.wav")).?;
    try db.selectsEdit(&.{@intCast(soft.id)}, .tag, "Keeper", -1, -1, true);
    try db.selectsEdit(&.{@intCast(soft.id)}, .tag, "Field Rec", -1, -1, true);
    try db.selectsEdit(&.{@intCast(hard.id)}, .tag, "keeper", -1, -1, true);
    try db.selectsEdit(&.{@intCast(door.id)}, .tag, "Field Rec", -1, -1, true);

    var rows: [8]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "rain tag:keeper", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "tag:KEEPER tag:keeper", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "rain tag:keeper tag:\"field rec\"", null, &rows, rows.len));
    try std.testing.expectEqual(soft.id, rows[0].file_id);
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "tag:keeper tag:\"Field Rec\"", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "door.wav tag:\"field rec\"", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "rain tag:unused", null, &rows, rows.len));
    try std.testing.expect(search.parseSearchQuery("rain tag:a\x1fb").impossible);

    // Vector retrieval applies the same filter before its top-k cutoff.
    _ = try db.embeddings.setSemanticModel("test/tags", 2);
    for ([_]@TypeOf(soft){ soft, hard, door }) |file| try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(file.id), file.content_hash, &.{ 1, 0 });
    try std.testing.expectEqual(@as(usize, 1), try search.searchWithEmbedding(allocator, "storm tag:keeper tag:\"field rec\"", &.{ 1, 0 }, null, &rows, 1));
    try std.testing.expectEqual(soft.id, rows[0].file_id);
}
