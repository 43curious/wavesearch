//! Metadata tests, split from tests.zig.
const std = @import("std");
const db = @import("db.zig");
const audio = @import("audio.zig");
const scan_issues = @import("scan_issues.zig");
const search = @import("search.zig");
const main_c = @import("main_c.zig");
const vector = @import("vector.zig");
const abi_c = @import("c");
const support = @import("test_support.zig");
const allocator = support.allocator;
const io = support.io;
const repeatedString = support.repeatedString;
const Fixture = support.Fixture;
const writeWav = support.writeWav;
const openFixture = support.openFixture;
const rawScalar = support.rawScalar;
const rawExec = support.rawExec;
const rawText = support.rawText;

test "fast sparse WAV metadata finds LIST chunks after audio data" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "tail-metadata.wav", 10_000, 9);
    const original = try fixture.tmp.dir.readFileAlloc(io, "tail-metadata.wav", allocator, .limited(2 * 1024 * 1024));
    defer allocator.free(original);
    const text_value = "hidden tail";
    const list_payload_size: usize = 4 + 8 + text_value.len + (text_value.len & 1);
    const extended = try allocator.alloc(u8, original.len + 8 + list_payload_size);
    defer allocator.free(extended);
    @memcpy(extended[0..original.len], original);
    std.mem.writeInt(u32, extended[4..8], @intCast(extended.len - 8), .little);
    var position = original.len;
    @memcpy(extended[position..][0..4], "LIST");
    std.mem.writeInt(u32, extended[position + 4 ..][0..4], @intCast(list_payload_size), .little);
    position += 8;
    @memcpy(extended[position..][0..4], "INFO");
    position += 4;
    @memcpy(extended[position..][0..4], "INAM");
    std.mem.writeInt(u32, extended[position + 4 ..][0..4], text_value.len, .little);
    position += 8;
    @memcpy(extended[position..][0..text_value.len], text_value);
    if (text_value.len & 1 != 0) extended[position + text_value.len] = 0;
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "tail-metadata.wav", .data = extended });

    const path = try fixture.path("tail-metadata.wav");
    defer allocator.free(path);
    var metadata: std.ArrayList(u8) = .empty;
    defer metadata.deinit(allocator);
    try audio.appendMetadataTextIoSparse(allocator, &metadata, io, path, 256 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, metadata.items, "hidden tail") != null);

    // The scanner must preserve metadata, duration, and the existing hash
    // contract while its readers share a cached prefix and one descriptor.
    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    var size_bytes: [8]u8 = undefined;
    std.mem.writeInt(u64, &size_bytes, extended.len, .little);
    var hasher = std.hash.Wyhash.init(0);
    hasher.update(&size_bytes);
    hasher.update(extended);
    const raw_hash = hasher.final() & 0x7fff_ffff_ffff_ffff;
    const expected_hash: i64 = @intCast(if (raw_hash == 0) 1 else raw_hash);
    for ([_]search.IndexOptions{ .{}, .{ .fast = true }, .{ .deep = true } }, 0..) |options, i| {
        const folder_id: i32 = @intCast(i + 1);
        try search.indexFolderWithOptions(allocator, folder_id, root, options);
        var results: [1]main_c.WSResult = undefined;
        try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "hidden tail", folder_id, &results, results.len));
        try std.testing.expectEqual(@as(i32, 10_000), results[0].duration_ms);
        try std.testing.expectEqual(if (options.fast) -expected_hash else expected_hash, results[0].content_hash);
        try db.removeFolder(folder_id);
    }
}

fn appendMetadataChunk(bytes: *std.ArrayList(u8), id: []const u8, payload: []const u8) !void {
    try bytes.appendSlice(allocator, id);
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(payload.len), .little);
    try bytes.appendSlice(allocator, &size);
    try bytes.appendSlice(allocator, payload);
    if (payload.len & 1 != 0) try bytes.append(allocator, 0);
}

fn appendTagInteger(bytes: *std.ArrayList(u8), n: usize) !void {
    var value: [4]u8 = undefined;
    std.mem.writeInt(u32, &value, @intCast(n), .little);
    try bytes.appendSlice(allocator, &value);
}

fn appendID3Frame(bytes: *std.ArrayList(u8), id: *const [4]u8, value: []const u8) !void {
    try bytes.appendSlice(allocator, id);
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(value.len), .big);
    try bytes.appendSlice(allocator, &size);
    try bytes.appendSlice(allocator, &.{ 0, 0 });
    try bytes.appendSlice(allocator, value);
}

test "legacy MP3 footer descriptions are searchable without scanning payload or trusting other formats" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var footer: [128]u8 = @splat(0);
    @memcpy(footer[0..3], "TAG");
    @memcpy(footer[3..8], "caf\xe9 ");
    @memcpy(footer[33..40], "artistx");
    @memcpy(footer[63..69], "albumx");
    @memcpy(footer[97..104], "rivi\xe8re");
    footer[126] = 'Z'; // ID3v1.1 track byte must not become comment text.
    footer[127] = 255;
    // A sparse payload proves footer discovery does not traverse audio bytes.
    var sparse = try fixture.tmp.dir.createFile(io, "sparse.bin", .{ .read = true });
    defer sparse.close(io);
    const payload_size = 16 * 1024 * 1024;
    try sparse.setLength(io, payload_size + footer.len);
    try sparse.writePositionalAll(io, &footer, payload_size);
    var cancel = std.atomic.Value(bool).init(false);
    const reader = @import("audio_file.zig").Reader{ .handle = &sparse, .io = io, .size = payload_size + footer.len, .cancel = &cancel };
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    var reads: u64 = 0;
    @import("audio_file.zig").bytes_read = &reads;
    defer @import("audio_file.zig").bytes_read = null;
    try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .mp3, 128));
    try std.testing.expectEqual(@as(u64, 138), reads);
    try std.testing.expectEqualStrings("café rivière", description.items);
    all.clearRetainingCapacity();
    description.clearRetainingCapacity();
    try std.testing.expect(try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .mp3, 127));
    try std.testing.expectEqual(@as(usize, 0), all.items.len);
    cancel.store(true, .release);
    try std.testing.expectError(error.Cancelled, @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .mp3, 128));
    cancel.store(false, .release);
    // v1.0 keeps all 30 comment bytes; v1.1 excludes the binary track byte.
    @memset(footer[97..127], 'q');
    try sparse.writePositionalAll(io, &footer, payload_size);
    try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .mp3, 128));
    try std.testing.expect(std.mem.endsWith(u8, description.items, repeatedString("q", 30)));
    @memset(footer[97..125], 'q');
    footer[125] = 0;
    footer[126] = 'Z';
    try sparse.writePositionalAll(io, &footer, payload_size);
    all.clearRetainingCapacity();
    description.clearRetainingCapacity();
    try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .mp3, 128));
    try std.testing.expect(std.mem.endsWith(u8, description.items, repeatedString("q", 28)));
    @memset(footer[97..125], 0);
    @memcpy(footer[97..104], "rivi\xe8re");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "legacy.mp3", .data = &footer });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "not-mp3.aiff", .data = &footer });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "short.mp3", .data = footer[0..127] });
    var id3: std.ArrayList(u8) = .empty;
    defer id3.deinit(allocator);
    try id3.appendSlice(allocator, "ID3\x03\x00\x00\x00\x00\x00\x00");
    try appendID3Frame(&id3, "TIT2", "\x03modernonly");
    const size = id3.items.len - 10;
    for (0..4) |i| id3.items[6 + i] = @intCast((size >> @as(u6, @intCast((3 - i) * 7))) & 127);
    try id3.appendSlice(allocator, &footer);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "modern.mp3", .data = id3.items });
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [10]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "café rivière", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "artistx albumx", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "modernonly", null, &rows, rows.len));
    const legacy = (try db.inspectFile("legacy.mp3")).?;
    // Unchanged sources indexed by the previous extractor must refresh once.
    db.close();
    try rawExec(fixture.db_path, "UPDATE file_audio_metadata SET extraction_version=2; UPDATE files SET search_text=name,description='';");
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    try std.testing.expectEqual(legacy.id, (try db.inspectFile("legacy.mp3")).?.id);
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "café rivière", null, &rows, rows.len));
}

test "ID3 format prefixes reject hostile lengths and unsupported frames preserve later text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cases = [_]struct { version: u8, flags: u8, body: []const u8, malformed: bool = true }{
        .{ .version = 3, .flags = 0x20, .body = "\x07" },
        .{ .version = 4, .flags = 0x40, .body = "\xff" },
        .{ .version = 4, .flags = 0x01, .body = "\x00\x00\x00" },
        .{ .version = 4, .flags = 0x01, .body = "\xff\x00\x00\x00\x00x" },
        .{ .version = 4, .flags = 0x01, .body = "\x7f\x7f\x7f\x7f\x00x" },
        .{ .version = 4, .flags = 0x08, .body = "compressed", .malformed = false },
        .{ .version = 4, .flags = 0x04, .body = "encrypted", .malformed = false },
        .{ .version = 3, .flags = 0x80, .body = "compressed", .malformed = false },
    };
    for (cases) |case| {
        var id3: std.ArrayList(u8) = .empty;
        defer id3.deinit(allocator);
        try id3.appendSlice(allocator, "ID3\x00\x00\x00\x00\x00\x00\x00");
        id3.items[3] = case.version;
        try appendID3Frame(&id3, "TIT2", case.body);
        id3.items[19] = case.flags;
        try appendID3Frame(&id3, "TIT2", "\x00recovered");
        const size = id3.items.len - 10;
        for (0..4) |i| id3.items[6 + i] = @intCast((size >> @as(u6, @intCast((3 - i) * 7))) & 127);
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "flags.mp3", .data = id3.items });
        var file = try fixture.tmp.dir.openFile(io, "flags.mp3", .{});
        defer file.close(io);
        var read_calls: usize = 5;
        const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = id3.items.len, .read_limit = &read_calls };
        var storage: [4096]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&storage);
        var all: std.ArrayList(u8) = .empty;
        var description: std.ArrayList(u8) = .empty;
        const result = @import("compressed_metadata.zig").read(fixed.allocator(), &all, &description, reader, .mp3, 64);
        if (case.malformed) {
            try std.testing.expectError(error.MalformedMetadata, result);
        } else {
            try std.testing.expect(try result);
            try std.testing.expectEqualStrings("recovered", description.items);
        }
    }
}

test "grouped ID3 text and data length indicators preserve Unicode and later frame offsets" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cases = [_]struct { version: u8, flags: u8, tag_flags: u8, name: []const u8 }{
        .{ .version = 3, .flags = 0x20, .tag_flags = 0, .name = "v3.mp3" },
        .{ .version = 4, .flags = 0x01, .tag_flags = 0, .name = "dli.mp3" },
        .{ .version = 4, .flags = 0x43, .tag_flags = 0, .name = "frame.mp3" },
        .{ .version = 4, .flags = 0x41, .tag_flags = 0x80, .name = "tag.mp3" },
    };
    for (cases) |case| {
        var id3: std.ArrayList(u8) = .empty;
        defer id3.deinit(allocator);
        try id3.appendSlice(allocator, "ID3\x00\x00\x00\x00\x00\x00\x00");
        id3.items[3] = case.version;
        id3.items[5] = case.tag_flags;
        var payload: std.ArrayList(u8) = .empty;
        defer payload.deinit(allocator);
        const data = if (case.version == 3) "\x00SM_Description\x00caf\xe9 lluvia" else "\x03SM_Description\x00café lluvia 東京";
        const grouped = case.flags & (if (case.version == 3) @as(u8, 0x20) else 0x40) != 0;
        if (grouped) {
            try payload.append(allocator, if (case.version == 3) @as(u8, 0x7f) else 0xff);
            // Physical unsynchronisation inserts a zero before the DLI's first zero.
            if (case.version == 4) try payload.append(allocator, 0);
        }
        if (case.version == 4) try payload.appendSlice(allocator, &.{ 0, 0, 0, @intCast(data.len) });
        try payload.appendSlice(allocator, data);
        const frame_start = id3.items.len;
        // Sizes below 128 have the same big-endian/synchsafe representation.
        try appendID3Frame(&id3, "TXXX", payload.items);
        id3.items[frame_start + 9] = case.flags;
        try appendID3Frame(&id3, "COMM", "\x00eng\x00afterframe");
        const size = id3.items.len - 10;
        for (0..4) |i| id3.items[6 + i] = @intCast((size >> @as(u6, @intCast((3 - i) * 7))) & 127);
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = case.name, .data = id3.items });
        var file = try fixture.tmp.dir.openFile(io, case.name, .{});
        defer file.close(io);
        const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = id3.items.len };
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(allocator);
        var description: std.ArrayList(u8) = .empty;
        defer description.deinit(allocator);
        try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .mp3, 256 * 1024));
        try std.testing.expectEqualStrings(if (case.version == 3) "café lluvia afterframe" else "café lluvia 東京 afterframe", description.items);
    }
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [8]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 4), try search.search(allocator, "café lluvia", null, &rows, rows.len));
    const original = (try db.inspectFile("frame.mp3")).?;
    db.close();
    try rawExec(fixture.db_path, "UPDATE file_audio_metadata SET extraction_version=4; UPDATE files SET search_text=name,description='';");
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    try std.testing.expectEqual(original.id, (try db.inspectFile("frame.mp3")).?.id);
    try std.testing.expectEqual(@as(usize, 4), try search.search(allocator, "café lluvia", null, &rows, rows.len));
}

test "whole-tag ID3 unsynchronisation restores legacy Unicode within the scan budget" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const cases = [_]struct { name: []const u8, version: u8, flags: u8, body: []const u8, description: []const u8 }{
        .{
            .name = "v22.mp3",
            .version = 2,
            .flags = 0x80,
            .body = "TT2\x00\x00\x07\x01\xff\x00\xfe\x71\x67\xac\x4e" ++
                "COM\x00\x00\x0e\x00eng\x00riverside\x00",
            .description = "東京 riverside",
        },
        .{
            .name = "v23.mp3",
            .version = 3,
            .flags = 0xc0,
            .body = "\x00\x00\x00\x06\x00\x00\x00\x00\x00\x01" ++ // Extended header with one byte of padding.
                "TIT2\x00\x00\x00\x07\x00\x00\x01\xff\x00\xfe\x71\x67\xac\x4e" ++
                "COMM\x00\x00\x00\x0c\x00\x00\x00eng\x00vintage\x00",
            .description = "東京 vintage",
        },
    };
    const metadata = @import("compressed_metadata.zig");
    for (cases) |case| {
        var tag: std.ArrayList(u8) = .empty;
        defer tag.deinit(allocator);
        try tag.appendSlice(allocator, &.{ 'I', 'D', '3', case.version, 0, case.flags, 0, 0, 0, @intCast(case.body.len) });
        try tag.appendSlice(allocator, case.body);
        try tag.appendSlice(allocator, "outside tag");
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = case.name, .data = tag.items });
        var file = try fixture.tmp.dir.openFile(io, case.name, .{});
        defer file.close(io);
        const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = tag.items.len };
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(allocator);
        var description: std.ArrayList(u8) = .empty;
        defer description.deinit(allocator);
        try std.testing.expect(try metadata.read(allocator, &all, &description, reader, .mp3, case.body.len - 1));
        try std.testing.expectEqualStrings("", all.items);
        try std.testing.expect(!try metadata.read(allocator, &all, &description, reader, .mp3, case.body.len));
        try std.testing.expectEqualStrings(case.description, description.items);
        try std.testing.expectEqualStrings(case.description, all.items);
    }

    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [8]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "東京", null, &rows, rows.len));
    const original = (try db.inspectFile("v23.mp3")).?;
    db.close();
    try rawExec(fixture.db_path, "UPDATE file_audio_metadata SET extraction_version=6,limited=1; UPDATE files SET search_text=name,description='';");
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    try std.testing.expectEqual(original.id, (try db.inspectFile("v23.mp3")).?.id);
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "vintage", null, &rows, rows.len));
}

test "compressed metadata skips large artwork and indexes Unicode duplicate and vendor values" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var id3: std.ArrayList(u8) = .empty;
    defer id3.deinit(allocator);
    try id3.appendSlice(allocator, "ID3\x03\x00\x00\x00\x00\x00\x00");
    const artwork = try allocator.alloc(u8, 6 * 1024 * 1024);
    defer allocator.free(artwork);
    @memset(artwork, 'x');
    try appendID3Frame(&id3, "APIC", artwork);
    try appendID3Frame(&id3, "TIT2", "\x01\xff\xfe\x71\x67\xac\x4e");
    try appendID3Frame(&id3, "TXXX", "\x03SM_Description\x00café lluvia");
    try appendID3Frame(&id3, "TXXX", "\x03ASWG_fxName\x00puerta suave");
    try appendID3Frame(&id3, "COMM", "\x00eng\x00rivi\xe8re");
    const size = id3.items.len - 10;
    for (0..4) |i| id3.items[6 + i] = @intCast((size >> @as(u6, @intCast((3 - i) * 7))) & 127);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "AIRBlow_opaque.mp3", .data = id3.items });

    var comments: std.ArrayList(u8) = .empty;
    defer comments.deinit(allocator);
    try appendTagInteger(&comments, 0);
    try appendTagInteger(&comments, 5);
    for ([_][]const u8{ "TITLE=море 東京", "DESCRIPTION=océano", "description=café lluvia", "ASWG_FXNAME=puerta suave", "METADATA_BLOCK_PICTURE=" }) |field| {
        const picture = std.mem.endsWith(u8, field, "PICTURE=");
        try appendTagInteger(&comments, field.len + if (picture) artwork.len else @as(usize, 0));
        try comments.appendSlice(allocator, field);
        if (picture) try comments.appendSlice(allocator, artwork);
    }
    var flac: std.ArrayList(u8) = .empty;
    defer flac.deinit(allocator);
    try flac.appendSlice(allocator, "fLaC\x84");
    var length: [3]u8 = undefined;
    std.mem.writeInt(u24, &length, @intCast(comments.items.len), .big);
    try flac.appendSlice(allocator, &length);
    try flac.appendSlice(allocator, comments.items);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "unknown.flac", .data = flac.items });

    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    for ([_][]const u8{ "AIRBlow_opaque.mp3", "unknown.flac" }) |name| {
        var file = try fixture.tmp.dir.openFile(io, name, .{});
        defer file.close(io);
        const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = (try file.stat(io)).size };
        all.clearRetainingCapacity();
        description.clearRetainingCapacity();
        var reads: u64 = 0;
        @import("audio_file.zig").bytes_read = &reads;
        defer @import("audio_file.zig").bytes_read = null;
        try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .sniff, 256 * 1024));
        try std.testing.expect(reads < 2048);
        try std.testing.expect(std.mem.indexOf(u8, description.items, "東京") != null);
        try std.testing.expect(std.mem.indexOf(u8, description.items, "café lluvia") != null);
        try std.testing.expect(std.mem.indexOf(u8, description.items, "puerta suave") != null);
        try std.testing.expect(std.mem.indexOf(u8, all.items, "xxxx") == null);
        std.debug.print("compressed metadata: {s} source={d} reader_bytes={d}\n", .{ name, reader.size, reads });
        try std.testing.expect(try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .sniff, 1));
    }
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "broken.mp3", .data = "ID3\x04\x00\x00\xff\xff\xff\xff" });
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "missing.mp3", .data = "no tags" });
    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    var rows: [10]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "東京", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "café lluvia", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cat:AIRBlow", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cat:airblow", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "CAT:AIRBLOW", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "東京 cat:AIRBlow", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "東京 cat:unknown", null, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "cat:AIRBlow >1s", null, &rows, rows.len));
    var categories: [4]main_c.WSCategory = @splat(std.mem.zeroes(main_c.WSCategory));
    for (&categories) |*category| category.struct_size = @sizeOf(main_c.WSCategory);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_category_list_v1(-1, &categories, categories.len));
    try std.testing.expectEqualStrings("AIRBlow", std.mem.sliceTo(&categories[0].cat_id, 0));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_category_list_v1(2, &categories, categories.len));
    std.debug.print("compressed fixture catalog_bytes={d} files=4 (synthetic, analysis excluded)\n", .{try rawScalar(fixture.db_path, "SELECT page_count*page_size FROM pragma_page_count(),pragma_page_size()")});
    const known = (try db.inspectFile("AIRBlow_opaque.mp3")).?;
    const unknown = (try db.inspectFile("unknown.flac")).?;
    // Both vector and lexical retrieval must apply facets before top-k cutoff.
    _ = try db.embeddings.setSemanticModel("test/ucs", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(known.id), known.content_hash, &.{ 1, 0 });
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(unknown.id), unknown.content_hash, &.{ 1, 0 });
    try std.testing.expectEqual(@as(usize, 1), try search.searchWithEmbedding(allocator, "cat:AIRBlow 東京", &.{ 1, 0 }, null, &rows, 1));
    try std.testing.expectEqual(known.id, rows[0].file_id);
    try std.testing.expectEqual(@as(usize, 1), try search.searchWithEmbedding(allocator, "cat:airblow 東京", &.{ 1, 0 }, null, &rows, 1));
    try std.testing.expectEqual(known.id, rows[0].file_id);
    // Category-only semantic retrieval must exercise the idx_files_ucs query path cleanly.
    const cat_only = (try db.embeddings.streamActiveVectorTopKWithMode(allocator, &.{ 1, 0 }, .{ .category = @import("ucs.zig").lookup("AIRBlow") }, 4, .quantized)).?;
    defer allocator.free(cat_only.matches);
    try std.testing.expectEqual(@as(usize, 1), cat_only.matches.len);
    try std.testing.expectEqual(known.id, cat_only.matches[0].file_id);
    const malformed = (try db.inspectFile("broken.mp3")).?;
    try std.testing.expectEqual(@as(u32, 1), (try db.fileMetadata(@intCast(malformed.id))).?.flags);
    try std.testing.expectEqual(@sizeOf(main_c.WSCategory), @sizeOf(abi_c.WSCategory));
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ "ALTER TABLE file_audio_metadata DROP COLUMN extraction_version; PRAGMA user_version=16;");
    try openFixture(&fixture);
    try std.testing.expectEqual(known.id, (try db.inspectFile("AIRBlow_opaque.mp3")).?.id);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cat:AIRBlow 東京", null, &rows, rows.len));
}

test "Ogg comments cross pages and malformed lengths or cancellation stay bounded" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    var comments: std.ArrayList(u8) = .empty;
    defer comments.deinit(allocator);
    try comments.appendSlice(allocator, "\x03vorbis");
    try appendTagInteger(&comments, 260);
    try comments.appendSlice(allocator, &(@as([260]u8, @splat('v'))));
    try appendTagInteger(&comments, 2);
    for ([_][]const u8{ "TITLE=雨 東京", "DESCRIPTION=café" }) |field| {
        try appendTagInteger(&comments, field.len);
        try comments.appendSlice(allocator, field);
    }
    try comments.append(allocator, 1);
    var ogg: std.ArrayList(u8) = .empty;
    defer ogg.deinit(allocator);
    const packets = [_][]const u8{ "\x01vorbis", comments.items[0..255], comments.items[255..] };
    for (packets, 0..) |packet, index| {
        var page: [28]u8 = @splat(0);
        @memcpy(page[0..4], "OggS");
        page[5] = if (index == 0) 2 else if (index == 2) 1 else 0;
        page[14] = 1;
        page[18] = @intCast(index);
        page[26] = 1;
        page[27] = @intCast(packet.len);
        try ogg.appendSlice(allocator, &page);
        try ogg.appendSlice(allocator, packet);
    }
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "test.ogg", .data = ogg.items });
    var file = try fixture.tmp.dir.openFile(io, "test.ogg", .{});
    defer file.close(io);
    var token: std.atomic.Value(bool) = .init(false);
    const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = ogg.items.len, .cancel = &token };
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .sniff, 256 * 1024));
    try std.testing.expectEqualStrings("雨 東京 café", description.items);
    token.store(true, .release);
    try std.testing.expectError(error.Cancelled, @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .sniff, 256 * 1024));
    token.store(false, .release);
    ogg.items[27] = 255; // Declared identification packet crosses unrelated pages.
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "test.ogg", .data = ogg.items });
    try std.testing.expectError(error.MalformedMetadata, @import("compressed_metadata.zig").read(allocator, &all, &description, reader, .sniff, 256 * 1024));
}

fn metadataWav(dir: std.Io.Dir, name: []const u8, xml: []const u8, data_size: usize) !void {
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, "RIFF\x00\x00\x00\x00WAVE");
    // Odd-sized unknown chunks exercise padding without treating them as text.
    try appendMetadataChunk(&bytes, "JUNK", "not searchable junk");
    try appendMetadataChunk(&bytes, "fmt ", &.{ 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0 });
    var bext: [602]u8 = @splat(0);
    @memcpy(bext[0.."雨 café".len], "雨 café");
    // Binary UMID bytes used to be mistaken for descriptive text.
    @memcpy(bext[360..370], "binaryjunk");
    try appendMetadataChunk(&bytes, "bext", &bext);
    try bytes.appendSlice(allocator, "data");
    var size: [4]u8 = undefined;
    std.mem.writeInt(u32, &size, @intCast(data_size), .little);
    try bytes.appendSlice(allocator, &size);
    const first = bytes.items.len;
    try bytes.resize(allocator, first + data_size);
    @memset(bytes.items[first..], 0);
    try appendMetadataChunk(&bytes, "iXML", xml);
    try appendMetadataChunk(&bytes, "LIST", "INFOICMT\x0c\x00\x00\x00puerta suave");
    std.mem.writeInt(u32, bytes.items[4..8], @intCast(bytes.items.len - 8), .little);
    try dir.writeFile(io, .{ .sub_path = name, .data = bytes.items });
}

test "UTF-16 XML rejects incomplete code units and invalid surrogate pairs within bounded reads" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for ([_][]const u8{ "\xff\xfe<", "\xfe\xff\xd8\x00", "\xff\xfe\x00\xdc", "\xff\xfe\x00\xd8A\x00", "\xff\xfe\x00\x00<\x00\x00\x00" }) |payload| {
        var bytes: std.ArrayList(u8) = .empty;
        defer bytes.deinit(allocator);
        try bytes.appendSlice(allocator, "RIFF\x00\x00\x00\x00WAVE");
        try appendMetadataChunk(&bytes, "iXML", payload);
        std.mem.writeInt(u32, bytes.items[4..8], @intCast(bytes.items.len - 8), .little);
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "limited.wav", .data = bytes.items });
        var file = try fixture.tmp.dir.openFile(io, "limited.wav", .{});
        defer file.close(io);
        var read_calls: usize = 3; // RIFF, chunk header, one budgeted payload.
        const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = bytes.items.len, .read_limit = &read_calls };
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(allocator);
        var description: std.ArrayList(u8) = .empty;
        defer description.deinit(allocator);
        try std.testing.expect(try @import("wav_metadata.zig").read(allocator, &all, &description, reader, payload.len, null));
        try std.testing.expectEqual(@as(usize, 0), all.items.len);
        try std.testing.expectEqual(@as(usize, 0), description.items.len);
    }
}

test "UTF-16 WAV XML indexes Unicode descriptions without exposing markup or external entities" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const xml = "<?xml version='1.0' encoding='UTF-16'?><!DOCTYPE x [<!ENTITY hidden SYSTEM 'file:///not-opened'>]><BWFXML attr='attributejunk' dm:logComment='attributeriver'><NOTE>explosi&#xF3;n café <![CDATA[東京 🌊]]> &hidden;</NOTE><PRIVATE>privatevalue</PRIVATE></BWFXML>";
    const units = try std.unicode.utf8ToUtf16LeAlloc(allocator, xml);
    defer allocator.free(units);
    for ([_]std.builtin.Endian{ .little, .big }) |endian| {
        const bytes = try allocator.alloc(u8, 2 + units.len * 2);
        defer allocator.free(bytes);
        std.mem.writeInt(u16, bytes[0..2], 0xfeff, endian);
        for (units, 0..) |unit, i| std.mem.writeInt(u16, bytes[2 + i * 2 ..][0..2], std.mem.littleToNative(u16, unit), endian);
        const name = if (endian == .little) "little.wav" else "big.wav";
        try metadataWav(fixture.tmp.dir, name, bytes, 16000);
        var file = try fixture.tmp.dir.openFile(io, name, .{});
        defer file.close(io);
        const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = (try file.stat(io)).size };
        var all: std.ArrayList(u8) = .empty;
        defer all.deinit(allocator);
        var description: std.ArrayList(u8) = .empty;
        defer description.deinit(allocator);
        try std.testing.expect(!try @import("wav_metadata.zig").read(allocator, &all, &description, reader, 256 * 1024, null));
        try std.testing.expect(std.mem.indexOf(u8, description.items, "explosión café 東京 🌊") != null);
        try std.testing.expect(std.mem.indexOf(u8, description.items, "attributeriver") != null);
        try std.testing.expect(std.mem.indexOf(u8, all.items, "privatevalue") != null);
        for ([_][]const u8{ "attributejunk", "not opened", "hidden", "bwFXML" }) |noise|
            try std.testing.expect(std.mem.indexOf(u8, all.items, noise) == null);
    }
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "explosión 東京", null, &rows, rows.len));
    const original = (try db.inspectFile("little.wav")).?;
    db.close();
    try rawExec(fixture.db_path, "UPDATE file_audio_metadata SET extraction_version=3; UPDATE files SET search_text=name,description='';");
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    try std.testing.expectEqual(original.id, (try db.inspectFile("little.wav")).?.id);
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "explosión 東京", null, &rows, rows.len));
}

test "XMP descriptive attributes refresh previous extraction rows while retaining IDs and analysis" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const xml = "<x:xmpmeta xmlns:x='adobe:ns:meta/'><rdf:RDF xmlns:rdf='http://www.w3.org/1999/02/22-rdf-syntax-ns#'><rdf:Description xmlns:dc='http://purl.org/dc/elements/1.1/' xmlns:dm='http://ns.adobe.com/xmp/1.0/DynamicMedia/' xmlns:NOTE='https://example.invalid/namespacejunk' dc:title='río caf&#233;' dm:logComment=\"marea suave 東京 &#x1F30A;\" private='attributejunk' rdf:about='resourcejunk'/></rdf:RDF></x:xmpmeta>";
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, "RIFF\x00\x00\x00\x00WAVE");
    try appendMetadataChunk(&bytes, "fmt ", &.{ 1, 0, 1, 0, 0x40, 0x1f, 0, 0, 0x80, 0x3e, 0, 0, 2, 0, 16, 0 });
    const pcm = try allocator.alloc(u8, 16000);
    defer allocator.free(pcm);
    @memset(pcm, 0);
    try appendMetadataChunk(&bytes, "data", pcm);
    try appendMetadataChunk(&bytes, "_PMX", xml);
    std.mem.writeInt(u32, bytes.items[4..8], @intCast(bytes.items.len - 8), .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "opaque.wav", .data = bytes.items });
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "café marea 東京", null, &rows, rows.len));
    for ([_][]const u8{ "namespacejunk", "attributejunk", "resourcejunk" }) |noise|
        try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, noise, null, &rows, rows.len));
    const old = (try db.inspectFile("opaque.wav")).?;
    _ = try db.embeddings.setSemanticModel("xmp-attributes", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(old.id), old.content_hash, &.{ 1, 0 });
    db.close();
    try rawExec(fixture.db_path, "UPDATE file_audio_metadata SET extraction_version=5; UPDATE files SET search_text=name,description='';");
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    try std.testing.expectEqual(old.id, (try db.inspectFile("opaque.wav")).?.id);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "café marea 東京", null, &rows, rows.len));
    try std.testing.expectEqual(@as(u32, 8000), (try db.fileMetadata(@intCast(old.id))).?.sample_rate);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
    const after = try fixture.tmp.dir.readFileAlloc(io, "opaque.wav", allocator, .limited(bytes.items.len + 1));
    defer allocator.free(after);
    try std.testing.expectEqualSlices(u8, bytes.items, after);
}

test "structured sparse metadata preserves Unicode entities and private values without markup noise" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const xml = "<?xml version='1.0'?><BWFXML attr='attributejunk > ignored'><NOTE>explosi&#xF3;n café 東京 <![CDATA[ lluvia ]]></NOTE><PRIVATE>customvalue</PRIVATE><!-- commentjunk --></BWFXML>";
    try metadataWav(fixture.tmp.dir, "opaque.wav", xml, 20 * 1024 * 1024);
    const path = try fixture.path("opaque.wav");
    defer allocator.free(path);
    var file = try fixture.tmp.dir.openFile(io, "opaque.wav", .{});
    defer file.close(io);
    const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = (try file.stat(io)).size };
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    var bytes_read: u64 = 0;
    @import("audio_file.zig").bytes_read = &bytes_read;
    defer @import("audio_file.zig").bytes_read = null;
    const limited = try @import("wav_metadata.zig").read(allocator, &all, &description, reader, 2 * 1024 * 1024, null);
    try std.testing.expect(!limited);
    const sparse_bytes = bytes_read;
    try std.testing.expect(sparse_bytes < 2048);
    for ([_][]const u8{ "雨 café", "explosión café 東京", "lluvia", "puerta suave", "customvalue" }) |value| try std.testing.expect(std.mem.indexOf(u8, all.items, value) != null);
    try std.testing.expect(std.mem.indexOf(u8, description.items, "customvalue") == null);
    for ([_][]const u8{ "bwFXML", "attributejunk", "commentjunk", "binaryjunk" }) |value| try std.testing.expect(std.mem.indexOf(u8, all.items, value) == null);
    all.clearRetainingCapacity();
    bytes_read = 0;
    try audio.appendMetadataTextFromFileLimit(allocator, &all, reader, 2 * 1024 * 1024);
    const old_bytes = bytes_read;
    try std.testing.expect(std.mem.indexOf(u8, all.items, "customvalue") == null);
    try std.testing.expectEqual(@as(u64, 2 * 1024 * 1024), old_bytes);
    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    for ([_]search.IndexOptions{ .{}, .{ .fast = true }, .{ .deep = true } }, 0..) |options, i| {
        const folder: i32 = @intCast(i + 1);
        try search.indexFolderWithOptions(allocator, folder, root, options);
        var rows: [3]main_c.WSResult = undefined;
        for ([_][]const u8{ "東京", "customvalue", "puerta suave", "explosión café" }) |term| try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, term, folder, &rows, rows.len));
        for ([_][]const u8{ "attributejunk", "binaryjunk", "commentjunk", "BWFXML" }) |term| try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, term, folder, &rows, rows.len));
        const row = (try db.lookupFile(0, path)).?;
        var metadata = std.mem.zeroes(main_c.WSFileMetadata);
        metadata.struct_size = @sizeOf(main_c.WSFileMetadata);
        try std.testing.expectEqual(@as(c_int, 1), main_c.ws_file_metadata_v1(row.file_id, &metadata));
        try std.testing.expectEqual(@as(u32, 15), metadata.known_fields);
        try std.testing.expectEqual(@as(u32, 8000), metadata.sample_rate);
        try std.testing.expectEqual(@as(u32, 16), metadata.bit_depth);
        try std.testing.expectEqual(@as(u32, 1), metadata.channels);
        try std.testing.expectEqual(@as(u32, 0), metadata.flags);
        const previous = metadata;
        try std.testing.expectEqual(@as(c_int, 0), main_c.ws_file_metadata_v1(2_000_000_000, &metadata));
        try std.testing.expectEqualDeep(previous, metadata);
        metadata.struct_size = 1;
        const invalid = metadata;
        try std.testing.expectEqual(@as(c_int, -1), main_c.ws_file_metadata_v1(row.file_id, &metadata));
        try std.testing.expectEqualDeep(invalid, metadata);
        try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
        try db.removeFolder(folder);
    }
    std.debug.print("metadata reader: old_prefix_bytes={d}, sparse_bytes={d}, pcm_bytes={d}\n", .{ old_bytes, sparse_bytes, 20 * 1024 * 1024 });
}

test "metadata limits unknown formats migration and source changes remain explicit" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try metadataWav(fixture.tmp.dir, "opaque.wav", "<BWFXML><NOTE>long description</NOTE></BWFXML>", 16000);
    var file = try fixture.tmp.dir.openFile(io, "opaque.wav", .{});
    defer file.close(io);
    const reader = @import("audio_file.zig").Reader{ .handle = &file, .io = io, .size = (try file.stat(io)).size };
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var description: std.ArrayList(u8) = .empty;
    defer description.deinit(allocator);
    try std.testing.expect(try @import("wav_metadata.zig").read(allocator, &all, &description, reader, 20, null));
    var cancel = std.atomic.Value(bool).init(true);
    try std.testing.expectError(error.Cancelled, @import("wav_metadata.zig").read(allocator, &all, &description, reader, 1000, &cancel));
    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "unknown.mp3", .data = "unsupported" });
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    const old = (try db.inspectFile("opaque.wav")).?;
    const unknown = (try db.inspectFile("unknown.mp3")).?;
    try std.testing.expectEqual(@as(u32, 0), (try db.fileMetadata(@intCast(unknown.id))).?.known_fields);
    _ = try db.embeddings.setSemanticModel("metadata-migrate", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(old.id), old.content_hash, &.{ 1, 0 });
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ "PRAGMA user_version=15;");
    try openFixture(&fixture);
    try std.testing.expect((try db.fileMetadata(@intCast(old.id))) == null);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    // A normal fast re-index refreshes legacy rows once even with equal stats.
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });
    try std.testing.expectEqual(old.id, (try db.inspectFile("opaque.wav")).?.id);
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(@as(u32, 8000), (try db.fileMetadata(@intCast(old.id))).?.sample_rate);
    var changed = try fixture.tmp.dir.openFile(io, "opaque.wav", .{ .mode = .read_write });
    defer changed.close(io);
    // Locate fmt after the odd JUNK chunk, then change the real rate/byte-rate.
    try changed.writePositionalAll(io, &.{ 0x80, 0x3e, 0, 0, 0, 0x7d, 0, 0 }, 52);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .deep = true });
    try std.testing.expectEqual(@as(u32, 16000), (try db.fileMetadata(@intCast(old.id))).?.sample_rate);
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "curated descriptions boost literal metadata matches while exact filenames retain priority" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try db.applyFolderIndex(1, &.{
        .{ .path = "/root/ordinary.wav", .relative_path = "ordinary.wav", .name = "ordinary.wav", .search_text = "metal impact", .duration_ms = 1, .content_hash = 1, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/root/described.wav", .relative_path = "described.wav", .name = "described.wav", .search_text = "metal impact", .description = "metal impact", .duration_ms = 1, .content_hash = 2, .file_size = 1, .mtime_ns = 1 },
        .{ .path = "/root/metal impact.wav", .relative_path = "metal impact.wav", .name = "metal impact.wav", .search_text = "metal impact", .duration_ms = 1, .content_hash = 3, .file_size = 1, .mtime_ns = 1 },
    });
    var rows: [3]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 3), try search.search(allocator, "metal impact", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("metal impact.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqualStrings("described.wav", std.mem.sliceTo(&rows[1].name, 0));
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);
}

test "camelCase filenames preserve split tokens and bext fields stop at NUL" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "FootStep.wav", 500, 1);
    try writeWav(fixture.tmp.dir, "MetalDoorHit.wav", 500, 2);

    // Build a WAV whose bext Description has trailing stale bytes after NUL.
    const base = try fixture.tmp.dir.readFileAlloc(io, "FootStep.wav", allocator, .limited(256 * 1024));
    defer allocator.free(base);
    var wav: std.ArrayList(u8) = .empty;
    defer wav.deinit(allocator);
    try wav.appendSlice(allocator, base);
    var bext: [340]u8 = @splat(0);
    @memcpy(bext[0..12], "rainy street");
    bext[12] = 0;
    @memcpy(bext[13..24], "stale debris"[0..11]);
    try appendMetadataChunk(&wav, "bext", &bext);
    std.mem.writeInt(u32, wav.items[4..8], @intCast(wav.items.len - 8), .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "bext_nul.wav", .data = wav.items });

    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });

    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "step", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("FootStep.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "door hit", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("MetalDoorHit.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "rainy street", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("bext_nul.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "stale", 1, &rows, rows.len));
}

test "FLAC STREAMINFO duration/technical metadata, AIFF text chunks, and WAV LIST adtl labels" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // 1. Minimal FLAC with valid 34-byte STREAMINFO (48 kHz, 2 ch, 24-bit, 96000 frames = 2000 ms).
    var flac: [42]u8 = @splat(0);
    @memcpy(flac[0..4], "fLaC");
    flac[4] = 0x80; // last metadata block, type 0 (STREAMINFO)
    std.mem.writeInt(u24, flac[5..8], 34, .big);
    const packed_info: u64 = (@as(u64, 48_000) << 44) | (@as(u64, 1) << 41) | (@as(u64, 23) << 36) | 96_000;
    std.mem.writeInt(u64, flac[18..26], packed_info, .big);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "stereo_whoosh.flac", .data = &flac });

    // 2. Minimal AIFF with NAME and ANNO chunks.
    var aiff: std.ArrayList(u8) = .empty;
    defer aiff.deinit(allocator);
    try aiff.appendSlice(allocator, "FORM\x00\x00\x00\x00AIFF");
    try aiff.appendSlice(allocator, "NAME");
    var be_size: [4]u8 = undefined;
    std.mem.writeInt(u32, &be_size, 13, .big);
    try aiff.appendSlice(allocator, &be_size);
    try aiff.appendSlice(allocator, "glass shatter\x00");
    try aiff.appendSlice(allocator, "ANNO");
    std.mem.writeInt(u32, &be_size, 10, .big);
    try aiff.appendSlice(allocator, &be_size);
    try aiff.appendSlice(allocator, "crisp drop");
    std.mem.writeInt(u32, aiff.items[4..8], @intCast(aiff.items.len - 8), .big);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "opaque.aiff", .data = aiff.items });

    // 3. WAV with LIST adtl labl cue marker.
    try writeWav(fixture.tmp.dir, "cues.wav", 500, 3);
    const base_wav = try fixture.tmp.dir.readFileAlloc(io, "cues.wav", allocator, .limited(256 * 1024));
    defer allocator.free(base_wav);
    var adtl_payload: std.ArrayList(u8) = .empty;
    defer adtl_payload.deinit(allocator);
    try adtl_payload.appendSlice(allocator, "adtl");
    try appendMetadataChunk(&adtl_payload, "labl", "\x01\x00\x00\x00thunderclap\x00");
    var cue_wav: std.ArrayList(u8) = .empty;
    defer cue_wav.deinit(allocator);
    try cue_wav.appendSlice(allocator, base_wav);
    try appendMetadataChunk(&cue_wav, "LIST", adtl_payload.items);
    std.mem.writeInt(u32, cue_wav.items[4..8], @intCast(cue_wav.items.len - 8), .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "cues.wav", .data = cue_wav.items });

    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });

    const flac_row = (try db.inspectFile("stereo_whoosh.flac")).?;
    const flac_meta = (try db.fileMetadata(@intCast(flac_row.id))).?;
    try std.testing.expectEqual(@as(u32, 2), flac_meta.channels);
    try std.testing.expectEqual(@as(u32, 48_000), flac_meta.sample_rate);
    try std.testing.expectEqual(@as(u32, 24), flac_meta.bit_depth);
    try std.testing.expectEqual(@as(u32, 1), flac_meta.encoding);

    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "whoosh >1s <3s", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(i32, 2000), rows[0].duration_ms);
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "glass shatter", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("opaque.aiff", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "thunderclap", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("cues.wav", std.mem.sliceTo(&rows[0].name, 0));

    // Technical & format SFX filters join file_audio_metadata across lexical,
    // filter-only, and hybrid semantic searches.
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "ch:stereo sr:48k bits:24 fmt:flac", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("stereo_whoosh.flac", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "whoosh ch:2 sr:48000", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "ch:mono fmt:wav", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("cues.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "ch:mono ch:stereo", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "fmt:invalid", 1, &rows, rows.len));

    _ = try db.embeddings.setSemanticModel("test/tech-filter", 2);
    const wav_row = (try db.inspectFile("cues.wav")).?;
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(flac_row.id), flac_row.content_hash, &.{ 1, 0 });
    try db.embeddings.upsertSemanticEmbedding(allocator, @intCast(wav_row.id), wav_row.content_hash, &.{ 1, 0 });
    try std.testing.expectEqual(@as(usize, 1), try search.searchWithEmbedding(allocator, "whoosh ch:stereo sr:48k bits:24 fmt:flac", &.{ 1, 0 }, 1, &rows, 4));
    try std.testing.expectEqual(flac_row.id, rows[0].file_id);
}

fn appendMp4Box(out: *std.ArrayList(u8), id: *const [4]u8, payload: []const u8) !void {
    var size_buf: [4]u8 = undefined;
    std.mem.writeInt(u32, &size_buf, @intCast(8 + payload.len), .big);
    try out.appendSlice(allocator, &size_buf);
    try out.appendSlice(allocator, id);
    try out.appendSlice(allocator, payload);
}

test "M4A moov/udta/meta/ilst skips mdat and WAV indexes axml and embedded id3 chunks" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // Build an M4A with a 128 KiB mdat followed by moov/udta/meta/ilst.
    var data_payload: std.ArrayList(u8) = .empty;
    defer data_payload.deinit(allocator);
    try data_payload.appendSlice(allocator, "\x00\x00\x00\x01\x00\x00\x00\x00cyberpunk laser");
    var nam_box: std.ArrayList(u8) = .empty;
    defer nam_box.deinit(allocator);
    try appendMp4Box(&nam_box, "data", data_payload.items);
    var ilst_payload: std.ArrayList(u8) = .empty;
    defer ilst_payload.deinit(allocator);
    try appendMp4Box(&ilst_payload, "\xa9nam", nam_box.items);
    var meta_payload: std.ArrayList(u8) = .empty;
    defer meta_payload.deinit(allocator);
    try meta_payload.appendSlice(allocator, "\x00\x00\x00\x00");
    try appendMp4Box(&meta_payload, "ilst", ilst_payload.items);
    var udta_payload: std.ArrayList(u8) = .empty;
    defer udta_payload.deinit(allocator);
    try appendMp4Box(&udta_payload, "meta", meta_payload.items);
    var moov_payload: std.ArrayList(u8) = .empty;
    defer moov_payload.deinit(allocator);
    try appendMp4Box(&moov_payload, "udta", udta_payload.items);

    var m4a: std.ArrayList(u8) = .empty;
    defer m4a.deinit(allocator);
    try appendMp4Box(&m4a, "ftyp", "M4A \x00\x00\x00\x00M4A ");
    const mdat_zeros = try allocator.alloc(u8, 128 * 1024);
    defer allocator.free(mdat_zeros);
    @memset(mdat_zeros, 0x55);
    try appendMp4Box(&m4a, "mdat", mdat_zeros);
    try appendMp4Box(&m4a, "moov", moov_payload.items);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "opaque.m4a", .data = m4a.items });

    // Verify mdat is skipped (reader reads far less than 128 KiB).
    var m4a_file = try fixture.tmp.dir.openFile(io, "opaque.m4a", .{});
    defer m4a_file.close(io);
    var reads: u64 = 0;
    @import("audio_file.zig").bytes_read = &reads;
    defer @import("audio_file.zig").bytes_read = null;
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(allocator);
    var desc: std.ArrayList(u8) = .empty;
    defer desc.deinit(allocator);
    const reader = @import("audio_file.zig").Reader{ .handle = &m4a_file, .io = io, .size = m4a.items.len };
    try std.testing.expect(!try @import("compressed_metadata.zig").read(allocator, &all, &desc, reader, .sniff, 256 * 1024));
    try std.testing.expect(reads < 1024);
    try std.testing.expect(std.mem.indexOf(u8, desc.items, "cyberpunk laser") != null);

    // WAV with axml + embedded id3 chunks.
    try writeWav(fixture.tmp.dir, "extra.wav", 500, 4);
    const base_wav = try fixture.tmp.dir.readFileAlloc(io, "extra.wav", allocator, .limited(256 * 1024));
    defer allocator.free(base_wav);
    var id3_tag: std.ArrayList(u8) = .empty;
    defer id3_tag.deinit(allocator);
    var id3_frames: std.ArrayList(u8) = .empty;
    defer id3_frames.deinit(allocator);
    try appendID3Frame(&id3_frames, "TIT2", "\x03hydraulic hiss");
    try id3_tag.appendSlice(allocator, "ID3\x04\x00\x00");
    try id3_tag.appendSlice(allocator, &.{ 0, 0, @intCast((id3_frames.items.len >> 7) & 0x7f), @intCast(id3_frames.items.len & 0x7f) });
    try id3_tag.appendSlice(allocator, id3_frames.items);

    var wav: std.ArrayList(u8) = .empty;
    defer wav.deinit(allocator);
    try wav.appendSlice(allocator, base_wav);
    try appendMetadataChunk(&wav, "axml", "<ebuCoreMain><description>cavern echo</description></ebuCoreMain>");
    try appendMetadataChunk(&wav, "id3 ", id3_tag.items);
    std.mem.writeInt(u32, wav.items[4..8], @intCast(wav.items.len - 8), .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "extra.wav", .data = wav.items });

    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });

    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cyberpunk laser fmt:m4a", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("opaque.m4a", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cavern echo", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("extra.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "hydraulic hiss", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("extra.wav", std.mem.sliceTo(&rows[0].name, 0));
}

test "RF64 WAV extracts duration, technical metadata, and trailing metadata without reading PCM" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // Build an RF64 WAV with 64-bit ds64 sizes, a 16-bit 48 kHz stereo fmt chunk,
    // 1 second (192,000 bytes) of data, and trailing LIST INFO metadata.
    const data_len: u64 = 48_000 * 2 * 2; // 1000 ms
    var list_payload: std.ArrayList(u8) = .empty;
    defer list_payload.deinit(allocator);
    try list_payload.appendSlice(allocator, "INFO");
    try appendMetadataChunk(&list_payload, "INAM", "rf64 ambience\x00");
    const list_chunk_total: u64 = 8 + list_payload.items.len + (list_payload.items.len & 1);
    // 4 ("WAVE") + (8 + 28 ds64) + (8 + 16 fmt) + (8 + data_len) + list_chunk_total
    const riff_size64: u64 = 4 + 36 + 24 + 8 + data_len + list_chunk_total;

    var rf64: std.ArrayList(u8) = .empty;
    defer rf64.deinit(allocator);
    try rf64.appendSlice(allocator, "RF64\xff\xff\xff\xffWAVE");
    var ds64: [28]u8 = @splat(0);
    std.mem.writeInt(u64, ds64[0..8], riff_size64, .little);
    std.mem.writeInt(u64, ds64[8..16], data_len, .little);
    std.mem.writeInt(u64, ds64[16..24], 48_000, .little);
    try appendMetadataChunk(&rf64, "ds64", &ds64);
    var fmt: [16]u8 = @splat(0);
    std.mem.writeInt(u16, fmt[0..2], 1, .little); // PCM
    std.mem.writeInt(u16, fmt[2..4], 2, .little); // stereo
    std.mem.writeInt(u32, fmt[4..8], 48_000, .little);
    std.mem.writeInt(u32, fmt[8..12], 48_000 * 4, .little);
    std.mem.writeInt(u16, fmt[12..14], 4, .little);
    std.mem.writeInt(u16, fmt[14..16], 16, .little);
    try appendMetadataChunk(&rf64, "fmt ", &fmt);
    try rf64.appendSlice(allocator, "data\xff\xff\xff\xff");
    const pcm = try allocator.alloc(u8, @intCast(data_len));
    defer allocator.free(pcm);
    @memset(pcm, 0);
    try rf64.appendSlice(allocator, pcm);
    try appendMetadataChunk(&rf64, "LIST", list_payload.items);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "field.wav", .data = rf64.items });

    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });

    const row = (try db.inspectFile("field.wav")).?;
    const meta = (try db.fileMetadata(@intCast(row.id))).?;
    try std.testing.expectEqual(@as(u32, 2), meta.channels);
    try std.testing.expectEqual(@as(u32, 48_000), meta.sample_rate);
    try std.testing.expectEqual(@as(u32, 16), meta.bit_depth);

    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "rf64 ambience ch:stereo sr:48k", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(i32, 1000), rows[0].duration_ms);
}

test "embedded UCS CatID in iXML and FLAC Vorbis classifies opaque filenames" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // 1. Opaque WAV with embedded iXML <CATID>WOODHndl</CATID>.
    try writeWav(fixture.tmp.dir, "track01.wav", 500, 5);
    const base_wav = try fixture.tmp.dir.readFileAlloc(io, "track01.wav", allocator, .limited(256 * 1024));
    defer allocator.free(base_wav);
    var wav: std.ArrayList(u8) = .empty;
    defer wav.deinit(allocator);
    try wav.appendSlice(allocator, base_wav);
    try appendMetadataChunk(&wav, "iXML", "<BWFXML><UCS><CATID>WOODHndl</CATID></UCS></BWFXML>");
    std.mem.writeInt(u32, wav.items[4..8], @intCast(wav.items.len - 8), .little);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "track01.wav", .data = wav.items });

    // 2. Opaque FLAC with Vorbis comment CATID=AIRBlow.
    var comments: std.ArrayList(u8) = .empty;
    defer comments.deinit(allocator);
    try appendTagInteger(&comments, 1);
    try comments.append(allocator, 'v');
    try appendTagInteger(&comments, 1);
    const tag = "CATID=AIRBlow";
    try appendTagInteger(&comments, tag.len);
    try comments.appendSlice(allocator, tag);
    var flac: std.ArrayList(u8) = .empty;
    defer flac.deinit(allocator);
    try flac.appendSlice(allocator, "fLaC");
    try flac.append(allocator, 0x84); // last block, type 4 (VORBIS_COMMENT)
    var len24: [3]u8 = undefined;
    std.mem.writeInt(u24, &len24, @intCast(comments.items.len), .big);
    try flac.appendSlice(allocator, &len24);
    try flac.appendSlice(allocator, comments.items);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "track02.flac", .data = flac.items });

    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });

    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cat:WOODHndl", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("track01.wav", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "cat:airblow", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("track02.flac", std.mem.sliceTo(&rows[0].name, 0));
}

fn oggPage(out: *std.ArrayList(u8), flags: u8, granule: u64, sequence: u32, packet: []const u8) !void {
    std.debug.assert(packet.len < 255);
    var header: [28]u8 = @splat(0);
    @memcpy(header[0..4], "OggS");
    header[5] = flags;
    std.mem.writeInt(u64, header[6..14], granule, .little);
    std.mem.writeInt(u32, header[14..18], 7, .little);
    std.mem.writeInt(u32, header[18..22], sequence, .little);
    header[26] = 1;
    header[27] = @intCast(packet.len);
    try out.appendSlice(allocator, &header);
    try out.appendSlice(allocator, packet);
}

fn mp3Frames(out: *std.ArrayList(u8), header: [4]u8, length: usize, count: usize, first_payload: []const u8) !void {
    for (0..count) |i| {
        const start = out.items.len;
        try out.appendSlice(allocator, &header);
        if (i == 0) try out.appendSlice(allocator, first_payload);
        try out.appendNTimes(allocator, 0, length - (out.items.len - start));
    }
}

test "compressed containers report duration and technical headers without decoding" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    // Ogg Vorbis: 44.1 kHz stereo; the final page's granule is 88200 samples (2 s).
    var vorbis: std.ArrayList(u8) = .empty;
    defer vorbis.deinit(allocator);
    var ident: [30]u8 = @splat(0);
    @memcpy(ident[0..7], "\x01vorbis");
    ident[11] = 2;
    std.mem.writeInt(u32, ident[12..16], 44_100, .little);
    try oggPage(&vorbis, 2, 0, 0, &ident);
    try oggPage(&vorbis, 0, 44_100, 1, "audio");
    try oggPage(&vorbis, 4, 88_200, 2, "audio");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "vorbis_rain.ogg", .data = vorbis.items });

    // Opus: mono, 312 samples of pre-skip, 48 kHz granules for 1.5 s.
    var opus: std.ArrayList(u8) = .empty;
    defer opus.deinit(allocator);
    var head: [19]u8 = @splat(0);
    @memcpy(head[0..8], "OpusHead");
    head[8] = 1;
    head[9] = 1;
    std.mem.writeInt(u16, head[10..12], 312, .little);
    std.mem.writeInt(u32, head[12..16], 16_000, .little);
    try oggPage(&opus, 2, 0, 0, &head);
    try oggPage(&opus, 4, 72_000 + 312, 1, "audio");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "opus_wind.ogg", .data = opus.items });

    // MPEG-1 Layer III, 128 kbps, 44.1 kHz, mono: CBR frames of 417 bytes.
    // 100 frames = 41700 bytes = 2606 ms at 128 kbps.
    var cbr: std.ArrayList(u8) = .empty;
    defer cbr.deinit(allocator);
    try mp3Frames(&cbr, .{ 0xff, 0xfb, 0x90, 0xc0 }, 417, 100, "");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "cbr_door.mp3", .data = cbr.items });

    // VBR with a Xing header after an ID3v2 tag: 500 frames x 1152 / 48 kHz = 12 s.
    var vbr: std.ArrayList(u8) = .empty;
    defer vbr.deinit(allocator);
    try vbr.appendSlice(allocator, "ID3\x03\x00\x00\x00\x00\x00\x10");
    try vbr.appendNTimes(allocator, 0, 16);
    var xing: [32 + 12]u8 = @splat(0);
    @memcpy(xing[32..36], "Xing");
    std.mem.writeInt(u32, xing[36..40], 1, .big);
    std.mem.writeInt(u32, xing[40..44], 500, .big);
    // 48 kHz stereo 128 kbps: 384-byte frames.
    try mp3Frames(&vbr, .{ 0xff, 0xfb, 0x94, 0x00 }, 384, 3, &xing);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "vbr_engine.mp3", .data = vbr.items });

    // M4A: an audio trak with mdhd (96 kHz timescale, 3.5 s) and an ALAC entry.
    var mdhd: [24]u8 = @splat(0);
    std.mem.writeInt(u32, mdhd[12..16], 96_000, .big);
    std.mem.writeInt(u32, mdhd[16..20], 336_000, .big);
    var hdlr: [24]u8 = @splat(0);
    @memcpy(hdlr[8..12], "soun");
    var entry: [36]u8 = @splat(0);
    std.mem.writeInt(u32, entry[0..4], 36, .big);
    @memcpy(entry[4..8], "alac");
    std.mem.writeInt(u16, entry[24..26], 6, .big);
    std.mem.writeInt(u16, entry[26..28], 24, .big);
    var stsd_payload: [8 + 36]u8 = @splat(0);
    std.mem.writeInt(u32, stsd_payload[4..8], 1, .big);
    @memcpy(stsd_payload[8..], &entry);
    var stsd: std.ArrayList(u8) = .empty;
    defer stsd.deinit(allocator);
    try appendMp4Box(&stsd, "stsd", &stsd_payload);
    var stbl: std.ArrayList(u8) = .empty;
    defer stbl.deinit(allocator);
    try appendMp4Box(&stbl, "stbl", stsd.items);
    var minf: std.ArrayList(u8) = .empty;
    defer minf.deinit(allocator);
    try appendMp4Box(&minf, "minf", stbl.items);
    var mdia_payload: std.ArrayList(u8) = .empty;
    defer mdia_payload.deinit(allocator);
    try appendMp4Box(&mdia_payload, "mdhd", &mdhd);
    try appendMp4Box(&mdia_payload, "hdlr", &hdlr);
    try mdia_payload.appendSlice(allocator, minf.items);
    var mdia: std.ArrayList(u8) = .empty;
    defer mdia.deinit(allocator);
    try appendMp4Box(&mdia, "mdia", mdia_payload.items);
    var trak: std.ArrayList(u8) = .empty;
    defer trak.deinit(allocator);
    try appendMp4Box(&trak, "trak", mdia.items);
    var m4a: std.ArrayList(u8) = .empty;
    defer m4a.deinit(allocator);
    try appendMp4Box(&m4a, "ftyp", "M4A \x00\x00\x00\x00");
    try appendMp4Box(&m4a, "moov", trak.items);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "alac_surround.m4a", .data = m4a.items });

    // Frame-sync bytes in a non-MP3 path without ID3 are not trusted.
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "mislabeled_sync.flac", .data = cbr.items });

    // Technical iXML values stay out of search text; descriptive ones remain.
    try metadataWav(fixture.tmp.dir, "ixml.wav", "<BWFXML><FILE_UID>3F2504E0-4F89-11D3-9A0C-0305E82C3301</FILE_UID><TIMECODE>01:02:03:04</TIMECODE><SCENE>12A</SCENE><NOTE>creaky hinge 20240105</NOTE></BWFXML>", 16000);

    try openFixture(&fixture);
    const root = try fixture.path("");
    defer allocator.free(root);
    try search.indexFolderWithOptions(allocator, 1, root, .{ .fast = true });

    const Expected = struct { name: []const u8, duration_ms: i32, channels: u32, sample_rate: u32, bit_depth: u32 };
    for ([_]Expected{
        .{ .name = "vorbis_rain.ogg", .duration_ms = 2000, .channels = 2, .sample_rate = 44_100, .bit_depth = 0 },
        .{ .name = "opus_wind.ogg", .duration_ms = 1500, .channels = 1, .sample_rate = 16_000, .bit_depth = 0 },
        .{ .name = "cbr_door.mp3", .duration_ms = 2606, .channels = 1, .sample_rate = 44_100, .bit_depth = 0 },
        .{ .name = "vbr_engine.mp3", .duration_ms = 12_000, .channels = 2, .sample_rate = 48_000, .bit_depth = 0 },
        .{ .name = "alac_surround.m4a", .duration_ms = 3500, .channels = 6, .sample_rate = 96_000, .bit_depth = 24 },
    }) |expected| {
        const row = (try db.inspectFile(expected.name)).?;
        const sql = try std.fmt.allocPrintSentinel(allocator, "SELECT duration_ms FROM files WHERE id={d}", .{row.id}, 0);
        defer allocator.free(sql);
        try std.testing.expectEqual(@as(i64, expected.duration_ms), try rawScalar(fixture.db_path, sql));
        const metadata = (try db.fileMetadata(@intCast(row.id))).?;
        try std.testing.expectEqual(expected.channels, metadata.channels);
        try std.testing.expectEqual(expected.sample_rate, metadata.sample_rate);
        try std.testing.expectEqual(expected.bit_depth, metadata.bit_depth);
    }
    try std.testing.expectEqual(@as(i64, 0), try rawScalar(fixture.db_path, "SELECT duration_ms FROM files WHERE name='mislabeled_sync.flac'"));

    var rows: [8]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "fmt:mp3 >10s", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("vbr_engine.mp3", std.mem.sliceTo(&rows[0].name, 0));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "creaky 12A", 1, &rows, rows.len));
    for ([_][]const u8{ "3F2504E0", "01:02:03:04", "0305E82C3301" }) |noise|
        try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, noise, 1, &rows, rows.len));
}

test "hosts ask the core which formats it decodes" {
    try std.testing.expect(main_c.ws_capabilities() & abi_c.WS_CAP_CORE_FORMATS != 0);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_core_decodes_path("/Library/Rain.W64"));
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_core_decodes_path("take.aifc"));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_core_decodes_path("take.m4a"));
    try std.testing.expectEqual(@as(c_int, 0), main_c.ws_core_decodes_path(null));
}

test "Wave64 files index descriptive chunks, duration and technical metadata" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try metadataWav(fixture.tmp.dir, "source.wav", "<BWFXML><NOTE>granizo</NOTE></BWFXML>", 16000);
    const riff = try fixture.tmp.dir.readFileAlloc(io, "source.wav", allocator, .limited(1024 * 1024));
    defer allocator.free(riff);
    const w64 = try @import("wave64.zig").fromRiff(allocator, riff);
    defer allocator.free(w64);
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "hail.W64", .data = w64 });
    try fixture.tmp.dir.deleteFile(io, "source.wav");

    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [4]main_c.WSResult = undefined;
    for ([_][]const u8{ "granizo", "puerta suave", "café" }) |query| {
        try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, query, 1, &rows, rows.len));
        try std.testing.expectEqualStrings("hail.W64", std.mem.sliceTo(&rows[0].name, 0));
    }
    // 8,000 16-bit mono frames at 8 kHz.
    try std.testing.expectEqual(@as(c_int, 1000), rows[0].duration_ms);
    db.close();
    try std.testing.expectEqual(@as(i64, 8000), try rawScalar(fixture.db_path, "SELECT sample_rate FROM file_audio_metadata"));
    try std.testing.expectEqual(@as(i64, 0), try rawScalar(fixture.db_path, "SELECT limited FROM file_audio_metadata"));
}

test "BWF origination date, time and numeric references stay out of search text" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "take.wav", 500, 1);
    const base = try fixture.tmp.dir.readFileAlloc(io, "take.wav", allocator, .limited(256 * 1024));
    defer allocator.free(base);
    for ([_][2][]const u8{ .{ "numeric.wav", "0123456789ABCDEF42" }, .{ "worded.wav", "Hydrophone Session" } }) |case| {
        var wav: std.ArrayList(u8) = .empty;
        defer wav.deinit(allocator);
        try wav.appendSlice(allocator, base);
        var bext: [610]u8 = @splat(0);
        @memcpy(bext[0..12], "harbour buoy");
        @memcpy(bext[256..270], "Field Recorder");
        @memcpy(bext[288..][0..case[1].len], case[1]);
        @memcpy(bext[320..330], "2031-07-14");
        @memcpy(bext[330..338], "05:42:17");
        @memcpy(bext[602..610], "A=PCM,F=");
        try appendMetadataChunk(&wav, "bext", &bext);
        std.mem.writeInt(u32, wav.items[4..8], @intCast(wav.items.len - 8), .little);
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = case[0], .data = wav.items });
    }
    try fixture.tmp.dir.deleteFile(io, "take.wav");

    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 2), try search.search(allocator, "field recorder buoy", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "hydrophone", 1, &rows, rows.len));
    try std.testing.expectEqualStrings("worded.wav", std.mem.sliceTo(&rows[0].name, 0));
    for ([_][]const u8{ "2031", "05:42", "0123456789ABCDEF42" }) |noise|
        try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, noise, 1, &rows, rows.len));
}

test "parallel scan inspection publishes the same catalog as a serial scan" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    for (0..7) |folder| {
        const name = try std.fmt.allocPrint(allocator, "reel {d}", .{folder});
        defer allocator.free(name);
        try fixture.tmp.dir.createDir(io, name, .default_dir);
    }
    for (0..6) |folder| for (0..8) |take| {
        const name = try std.fmt.allocPrint(allocator, "reel {d}/take {d}.wav", .{ folder, take });
        defer allocator.free(name);
        try writeWav(fixture.tmp.dir, name, @intCast(50 + folder * 10 + take), @intCast(folder * 8 + take));
    };
    const serial_db = try fixture.path("serial.sqlite");
    defer allocator.free(serial_db);
    const parallel_db = try fixture.path("parallel.sqlite");
    defer allocator.free(parallel_db);
    // IDs, identities, technical metadata and search text must all match.
    const catalog =
        "SELECT group_concat(row, char(10)) FROM (SELECT f.id||'|'||f.relative_path||'|'||f.content_hash||'|'||f.identity_kind||'|'||f.duration_ms||'|'||f.search_text||'|'||coalesce(f.description,'')||'|'||coalesce(m.sample_rate,'')||'|'||coalesce(m.channels,'') AS row " ++
        "FROM files f LEFT JOIN file_audio_metadata m ON m.file_id=f.id ORDER BY f.id)";
    for (0..2) |round| {
        if (round == 1) {
            // Changed, removed and added files exercise retention beside inspection.
            try writeWav(fixture.tmp.dir, "reel 0/take 0.wav", 400, 99);
            try writeWav(fixture.tmp.dir, "reel 3/take 5.wav", 300, 98);
            try fixture.tmp.dir.deleteFile(io, "reel 1/take 2.wav");
            try fixture.tmp.dir.deleteFile(io, "reel 5/take 7.wav");
            try writeWav(fixture.tmp.dir, "reel 6/new take.wav", 120, 97);
        }
        for ([_][]const u8{ serial_db, parallel_db }, [_]u8{ 1, 4 }) |path, workers| {
            try db.open(allocator, path);
            defer db.close();
            try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .workers = workers });
        }
        const serial = try rawText(serial_db, catalog);
        defer allocator.free(serial);
        const parallel = try rawText(parallel_db, catalog);
        defer allocator.free(parallel);
        try std.testing.expectEqual(@as(usize, if (round == 0) 48 else 47), std.mem.count(u8, serial, "\n") + 1);
        try std.testing.expectEqualStrings(serial, parallel);
    }
    // A file or folder nobody may read is skipped and listed: it keeps the rows
    // it had, while everything else in the library is updated.
    if (@import("builtin").os.tag == .windows) return;
    try writeWav(fixture.tmp.dir, "reel 2/locked.wav", 90, 7);
    const locked = try fixture.path("reel 2/locked.wav");
    defer allocator.free(locked);
    const locked_z = try allocator.dupeSentinel(u8, locked, 0);
    defer allocator.free(locked_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(locked_z.ptr, 0));
    defer _ = std.c.chmod(locked_z.ptr, 0o644);
    try db.open(allocator, parallel_db);
    defer db.close();
    const sealed = try fixture.path("reel 4");
    defer allocator.free(sealed);
    const sealed_z = try allocator.dupeSentinel(u8, sealed, 0);
    defer allocator.free(sealed_z);
    try std.testing.expectEqual(@as(c_int, 0), std.c.chmod(sealed_z.ptr, 0));
    defer _ = std.c.chmod(sealed_z.ptr, 0o755);
    for ([_]u8{ 1, 4 }, 0..) |workers, round| {
        const name = try std.fmt.allocPrint(allocator, "reel 2/after {d}.wav", .{round});
        defer allocator.free(name);
        try writeWav(fixture.tmp.dir, name, 110, @intCast(40 + round));
        var issues: scan_issues.Report = .{ .allocator = allocator };
        defer issues.deinit();
        try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .workers = workers, .issues = &issues });
        try std.testing.expectEqual(@as(i32, @intCast(48 + round)), try db.countForFolder(1));
        try std.testing.expectEqual(2, issues.total);
        for (issues.items.items) |issue| {
            try std.testing.expectEqual(scan_issues.Reason.permission, issue.reason);
            try std.testing.expectEqualStrings(if (issue.is_directory) "reel 4" else "reel 2/locked.wav", issue.path);
        }
        // An indexed file that becomes unreadable stays searchable.
        try std.testing.expect(try db.inspectFile("reel 4/take 1.wav") != null);
    }
    // The library itself must be readable: nothing may be concluded without it.
    try std.testing.expectError(error.AccessDenied, search.indexFolderWithOptions(allocator, 2, sealed, .{}));
    try std.testing.expectEqual(49, try db.countForFolder(1));
}

test "metadata extractor refresh updates search_text and duration_ms while preserving analysis" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try writeWav(fixture.tmp.dir, "refresh_clip.wav", 800, 17);
    try openFixture(&fixture);
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });

    const before = (try db.inspectFile("refresh_clip.wav")).?;
    const file_id: i32 = @intCast(before.id);
    _ = try db.embeddings.setSemanticModel("test/meta-refresh", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, file_id, before.content_hash, &.{ 1, 0 });
    _ = try @import("acoustic.zig").indexPending(allocator, 1, 0);
    const wav_path = try fixture.path("refresh_clip.wav");
    defer allocator.free(wav_path);
    try support.legacy_waveforms.saveWaveformCacheBlob(wav_path, "WWF2");
    try db.selectsEdit(&.{file_id}, .tag, "keepme", -1, -1, true);
    db.close();

    // Simulate an older extractor with zero duration and an obsolete token in search_text.
    try rawExec(fixture.db_path, "UPDATE file_audio_metadata SET extraction_version=5; UPDATE files SET duration_ms=0, search_text='refresh clip obsoletetoken';");
    try openFixture(&fixture);

    var rows: [4]main_c.WSResult = undefined;
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "obsoletetoken", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, ">0.5s", 1, &rows, rows.len));

    // Rescan in the same fast hash mode without touching the source file.
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });

    const after = (try db.inspectFile("refresh_clip.wav")).?;
    try std.testing.expectEqual(before.id, after.id);
    // Duration and flattened search_text refreshed; obsolete token gone from Unicode & trigram.
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, ">0.5s", 1, &rows, rows.len));
    try std.testing.expect(rows[0].duration_ms >= 750);
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "obsoletetoken", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(usize, 0), try search.search(allocator, "soletetok", 1, &rows, rows.len));

    // Source-bound analysis and user selections survived.
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    try std.testing.expectEqual(@as(i64, 1), (try @import("acoustic.zig").status()).indexed);
    try std.testing.expectEqual(@as(usize, 1), try search.search(allocator, "tag:keepme", 1, &rows, rows.len));
    try std.testing.expectEqual(@as(u32, 0), (try db.backup.integrityCheck(true)).errors_found);

    // Next unchanged scan reuses the refreshed row (no generation bump).
    const rev_before = try db.catalogRevision();
    try search.indexFolderWithOptions(allocator, 1, fixture.root, .{ .fast = true });
    try std.testing.expectEqual(rev_before, try db.catalogRevision());
}
