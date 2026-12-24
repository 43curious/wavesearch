const std = @import("std");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const acoustic = @import("acoustic.zig");
const db = @import("db.zig");
const fingerprint = @import("fingerprint.zig");
const main_c = @import("main_c.zig");
const search = @import("search.zig");
const wav_edit = @import("wav_edit.zig");
const wav_export = @import("wav_export.zig");

fn readAll(dir: std.Io.Dir, name: []const u8) ![]u8 {
    return dir.readFileAlloc(io, name, allocator, .limited(4 * 1024 * 1024));
}

/// A WAV with chunks on both sides of its audio and an unpadded odd end.
fn writeDescribedWav(dir: std.Io.Dir, name: []const u8) !void {
    try support.writeWav(dir, name, 500, 19);
    const plain = try readAll(dir, name);
    defer allocator.free(plain);
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, plain[0..12]);
    var bext: [602]u8 = @splat(0);
    bext[0..8].* = "old rain".*;
    bext[256..264].* = "Recorder".*;
    try wav_export.appendChunk(allocator, &bytes, "bext", &.{&bext});
    try bytes.appendSlice(allocator, plain[12..]);
    try wav_export.appendChunk(allocator, &bytes, "iXML", &.{"<BWFXML><SCENE>12</SCENE><USER><NOTES>a &amp; b</NOTES></USER></BWFXML>"});
    try wav_export.appendChunk(allocator, &bytes, "LIST", &.{ "INFO", "INAM\x04\x00\x00\x00old\x00", "ISFT\x04\x00\x00\x00app\x00" });
    try wav_export.appendChunk(allocator, &bytes, "zzzz", &.{"odd"});
    _ = bytes.pop();
    std.mem.writeInt(u32, bytes.items[4..8], @intCast(bytes.items.len - 8), .little);
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes.items });
}

test "metadata edits keep audio bytes, other metadata and unrelated fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeDescribedWav(tmp.dir, "a.wav");
    const path = try tmp.dir.realPathFileAlloc(io, "a.wav", allocator);
    defer allocator.free(path);
    const before = try readAll(tmp.dir, "a.wav");
    defer allocator.free(before);
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const old = try wav_edit.read(arena, io, path);
    try std.testing.expectEqualStrings("old rain", old.description.?);
    try std.testing.expectEqualStrings("old", old.fxName.?);
    try std.testing.expectEqualStrings("a & b", old.notes.?);

    try wav_edit.write(allocator, io, path, .{ .description = "Lluvia <fuerte> & \"café\"", .fxName = "Heavy Rain", .catId = "rainconc", .creatorId = "JC" });
    const new = try wav_edit.read(arena, io, path);
    try std.testing.expectEqualStrings("Lluvia <fuerte> & \"café\"", new.description.?);
    try std.testing.expectEqualStrings("Heavy Rain", new.fxName.?);
    try std.testing.expectEqualStrings("RAINConc", new.catId.?);
    try std.testing.expectEqualStrings("JC", new.creatorId.?);
    try std.testing.expectEqualStrings("a & b", new.notes.?);
    const names = [_]struct { []const u8, wav_edit.Fields, ?[]const u8 }{
        .{ "/s/x.wav", new, "RAINConc_Heavy Rain_JC_NONE" },
        .{ "/s/Tin: roof_2.wav", .{ .catId = "RAINConc" }, "RAINConc_Tin  roof 2_NONE_NONE" },
        .{ "/s/RAINConc_Tin_AB_LIB.wav", .{ .catId = "", .creatorId = "JC" }, "RAINConc_Tin_JC_LIB" },
        .{ "/s/x.wav", .{ .fxName = "Tin" }, null },
    };
    for (names) |case| if (case[2]) |expected| {
        try std.testing.expectEqualStrings(expected, (try wav_edit.ucsName(arena, case[0], case[1])).?);
    } else try std.testing.expectEqual(null, try wav_edit.ucsName(arena, case[0], case[1]));

    const after = try readAll(tmp.dir, "a.wav");
    defer allocator.free(after);
    // Only the sizes, the description and the replaced chunks' names changed in place.
    const data = std.mem.indexOf(u8, before, "data").?;
    const xml = std.mem.indexOf(u8, before, "iXML").?;
    try std.testing.expectEqualSlices(u8, before[data..xml], after[data..xml]);
    try std.testing.expectEqualSlices(u8, before[20 + 256 .. data], after[20 + 256 .. data]);
    try std.testing.expectEqualStrings("JUNK", after[xml..][0..4]);
    try std.testing.expectEqual(after.len - 8, std.mem.readInt(u32, after[4..8], .little));
    try std.testing.expect(std.mem.indexOf(u8, after, "<SCENE>12</SCENE>") != null);
    try std.testing.expectEqual(1, std.mem.count(u8, after, "iXML"));
    try std.testing.expect(std.mem.indexOf(u8, after[xml..], "INAM\x0b\x00\x00\x00Heavy Rain\x00\x00ISFT\x04\x00\x00\x00app\x00") != null);

    // Clearing a field, and refusals that leave the file alone.
    try wav_edit.write(allocator, io, path, .{ .description = "", .notes = "" });
    const cleared = try wav_edit.read(arena, io, path);
    try std.testing.expectEqualStrings("", cleared.description.?);
    try std.testing.expectEqualStrings("", cleared.notes.?);
    try std.testing.expectEqualStrings("Heavy Rain", cleared.fxName.?);
    const settled = try readAll(tmp.dir, "a.wav");
    defer allocator.free(settled);
    try std.testing.expectError(error.UnknownCategory, wav_edit.write(allocator, io, path, .{ .catId = "nope" }));
    try std.testing.expectError(error.InvalidMetadataValue, wav_edit.write(allocator, io, path, .{ .notes = "\xff" }));
    const refused = try readAll(tmp.dir, "a.wav");
    defer allocator.free(refused);
    try std.testing.expectEqualSlices(u8, settled, refused);

    // Bytes after the container may matter to whoever wrote them.
    const trailing = try std.mem.concat(allocator, u8, &.{ settled, "tail" });
    defer allocator.free(trailing);
    try tmp.dir.writeFile(io, .{ .sub_path = "a.wav", .data = trailing });
    try std.testing.expectError(error.MetadataNotEditable, wav_edit.write(allocator, io, path, .{ .notes = "x" }));
}

test "an edit with a UCS rename keeps the file's ID, tags and analysis" {
    var fixture = try support.Fixture.init();
    defer fixture.deinit();
    try support.openFixture(&fixture);
    try fixture.tmp.dir.createDirPath(io, "sounds/nested");
    try writeDescribedWav(fixture.tmp.dir, "sounds/nested/old.wav");
    const root = try fixture.path("sounds");
    defer allocator.free(root);
    try search.indexFolder(allocator, 1, root);
    const old = (try db.inspectFile("nested/old.wav")).?;
    const id: i32 = @intCast(old.id);
    _ = try db.embeddings.setSemanticModel("edit-proof", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, id, old.content_hash, &.{ 1, 0 });
    _ = try acoustic.indexPending(allocator, 1, 1);
    const algorithm = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const fingerprints = (try db.fingerprints.fingerprintStatus(algorithm)).indexed;
    try std.testing.expect(fingerprints > 0);
    try support.storeWaveform(old);
    try std.testing.expectEqual(0, main_c.ws_selects_edit_v2(&[_]c_int{id}, 1, 1, "wet", -1, -1, 1));

    try std.testing.expectEqual(-1, main_c.ws_metadata_edit_v1(id, "{\"notes\":\"x\"}", 1)); // No category yet.
    try std.testing.expectEqualStrings("IncompleteUCSName", std.mem.span(main_c.ws_last_error_message()));
    const preview = main_c.ws_metadata_ucs_name_v1("/s/old.wav", "{\"catId\":\"RAINConc\"}").?;
    defer main_c.ws_selects_json_free_v1(preview);
    try std.testing.expectEqualStrings("RAINConc_old_NONE_NONE", std.mem.span(preview));
    try std.testing.expectEqual(-1, main_c.ws_metadata_edit_v1(id, "{\"scene\":\"x\"}", 0));
    const json = "{\"description\":\"thunder over tin\",\"fxName\":\"Storm\",\"catId\":\"RAINConc\"}";
    const name = "RAINConc_Storm_NONE_NONE.wav";
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "sounds/nested/" ++ name, .data = "taken" });
    try std.testing.expectEqual(-1, main_c.ws_metadata_edit_v1(id, json, 1));
    try std.testing.expectEqualStrings("PathAlreadyExists", std.mem.span(main_c.ws_last_error_message()));
    try std.testing.expectEqual(old.mtime_ns, (try db.inspectFile("nested/old.wav")).?.mtime_ns);
    try fixture.tmp.dir.deleteFile(io, "sounds/nested/" ++ name);
    try std.testing.expectEqual(0, main_c.ws_metadata_edit_v1(id, json, 1));

    const current = (try db.inspectFile("nested/" ++ name)).?;
    try std.testing.expectEqual(old.id, current.id);
    try std.testing.expect(current.file_size > old.file_size and current.content_hash != old.content_hash);
    try std.testing.expectEqual(1, (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(fingerprints, (try db.fingerprints.fingerprintStatus(algorithm)).indexed);
    var blob: [4096]u8 = undefined;
    try std.testing.expect(try db.waveforms.loadWaveformTierBlob(id, false, &blob) != null);
    const generation = try support.rawScalar(fixture.db_path, "SELECT generation FROM catalog_stats");
    // The row already matches the file, so a scan has nothing to change.
    try search.indexFolder(allocator, 1, root);
    try std.testing.expectEqual(generation, try support.rawScalar(fixture.db_path, "SELECT generation FROM catalog_stats"));
    try std.testing.expectEqual(1, (try db.embeddings.semanticStatus()).embedded_count);

    var row: [4]main_c.WSResult = undefined;
    const request = main_c.ws_query_create().?;
    defer main_c.ws_query_destroy(request);
    try std.testing.expectEqual(1, main_c.ws_selects_list_v1(request, 1, "wet", -1, 0, &row, 4));
    try std.testing.expectEqualStrings(name, support.resultName(&row[0]));
    try std.testing.expectEqual(1, try search.search(allocator, "thunder tin cat:RAINConc", null, &row, 4));
    try std.testing.expectEqual(0, (try db.backup.integrityCheck(true)).errors_found);

    // Changing only the capitalization is the same file, not a collision.
    try std.testing.expectEqual(0, main_c.ws_metadata_edit_v1(id, "{\"fxName\":\"STORM\"}", 1));
    try std.testing.expectEqual(old.id, (try db.inspectFile("nested/RAINConc_STORM_NONE_NONE.wav")).?.id);
    // A file changed elsewhere is left for the next scan.
    try support.writeWav(fixture.tmp.dir, "sounds/nested/RAINConc_STORM_NONE_NONE.wav", 900, 3);
    try std.testing.expectEqual(-1, main_c.ws_metadata_edit_v1(id, "{\"notes\":\"x\"}", 0));
    try std.testing.expectEqualStrings("StaleContentIdentity", std.mem.span(main_c.ws_last_error_message()));
}
