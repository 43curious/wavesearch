//! Migrations tests, split from tests.zig.
const std = @import("std");
const db = @import("db.zig");
const main_c = @import("main_c.zig");
const semantic = @import("semantic.zig");
const fingerprint = @import("fingerprint.zig");
const waveform = @import("waveform.zig");
const support = @import("test_support.zig");
const allocator = support.allocator;
const Fixture = support.Fixture;
const openFixture = support.openFixture;
const rawScalar = support.rawScalar;
const rawExec = support.rawExec;

test "fresh schema is current and future schemas are rejected" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    try std.testing.expectEqual(@as(i32, db.SCHEMA_VERSION), try db.schemaVersion());
    db.close();

    try rawExec(fixture.db_path, "PRAGMA user_version=99;");
    try std.testing.expectError(error.FutureSchemaVersion, db.open(allocator, fixture.db_path));
}

test "v4 migration creates current semantic failure fingerprint group and waveform schemas transactionally" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try rawExec(fixture.db_path, "CREATE TABLE files(" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT,folder_id INTEGER NOT NULL,path TEXT NOT NULL UNIQUE," ++
        "relative_path TEXT NOT NULL DEFAULT '',name TEXT NOT NULL,search_text TEXT NOT NULL DEFAULT ''," ++
        "duration_ms INTEGER NOT NULL DEFAULT 0,content_hash INTEGER NOT NULL DEFAULT 0,waveform BLOB," ++
        "file_size INTEGER NOT NULL DEFAULT -1,mtime_ns INTEGER NOT NULL DEFAULT -1);" ++
        "INSERT INTO files(id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,file_size,mtime_ns) " ++
        "VALUES(8,2,'/v4.wav','v4.wav','v4.wav','v4 wav',100,44,10,20);" ++
        "PRAGMA user_version=4;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    _ = try db.embeddings.setSemanticModel("test/model@1", 2);
    try db.embeddings.upsertSemanticEmbedding(allocator, 8, 44, &.{ 1, 0 });
    const status = try db.embeddings.semanticStatus();
    try std.testing.expectEqual(@as(i64, 1), status.embedded_count);
    try std.testing.expectEqual(@as(i64, 0), status.pending_count);
}

test "v5 migration adds current embedding failures fingerprints groups and waveform analysis" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ @import("schema_optimizations.zig").dropForTests);
    try rawExec(fixture.db_path, "DROP TRIGGER waveform_analysis_source_changed;DROP TRIGGER waveform_files_ai;DROP TRIGGER waveform_tier_rescan_au;DROP TRIGGER waveform_claim_source_changed;DROP TRIGGER waveform_claim_file_ad;DROP TABLE waveform_failures;DROP TABLE waveform_cache_state;DROP TABLE waveform_tiers;DROP TABLE waveform_analyses;DROP TRIGGER acoustic_edges_ai;DROP TRIGGER acoustic_edges_ad;DROP TABLE acoustic_group_state;DROP TABLE acoustic_groups;DROP TABLE acoustic_edges;DROP TABLE fingerprint_postings;DROP TABLE fingerprint_failures;DROP TABLE file_fingerprints;DROP TABLE fingerprint_algorithms;DROP TABLE embedding_failures;" ++ db.DROP_QUANTIZED_INDEX_SQL ++ "PRAGMA user_version=5;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    db.close();
    try std.testing.expectEqual(@as(i64, 1), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='embedding_failures';"));
    try std.testing.expectEqual(@as(i64, 1), try rawScalar(fixture.db_path, "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='file_fingerprints';"));
}

test "v6 migration preserves semantic rows and adds current derived schemas" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{
        .path = "/preserved.wav",
        .relative_path = "preserved.wav",
        .name = "preserved.wav",
        .search_text = "preserved wav",
        .duration_ms = 10,
        .content_hash = 55,
        .file_size = 4,
        .mtime_ns = 8,
    }};
    try db.applyFolderIndex(1, &files);
    _ = try db.embeddings.setSemanticModel("preserved/model@1", 2);
    const file_id: i32 = @intCast((try db.inspectFile("preserved.wav")).?.id);
    try db.embeddings.upsertSemanticEmbedding(allocator, file_id, 55, &.{ 1, 0 });
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ @import("schema_optimizations.zig").dropForTests);
    try rawExec(fixture.db_path, "DROP TRIGGER waveform_analysis_source_changed;DROP TRIGGER waveform_files_ai;DROP TRIGGER waveform_tier_rescan_au;DROP TRIGGER waveform_claim_source_changed;DROP TRIGGER waveform_claim_file_ad;DROP TABLE waveform_failures;DROP TABLE waveform_cache_state;DROP TABLE waveform_tiers;DROP TABLE waveform_analyses;DROP TRIGGER acoustic_edges_ai;DROP TRIGGER acoustic_edges_ad;DROP TABLE acoustic_group_state;DROP TABLE acoustic_groups;DROP TABLE acoustic_edges;DROP TABLE fingerprint_postings;DROP TABLE fingerprint_failures;DROP TABLE file_fingerprints;DROP TABLE fingerprint_algorithms;PRAGMA user_version=6;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    try std.testing.expectEqual(@as(i64, 1), (try db.embeddings.semanticStatus()).embedded_count);
    _ = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
}

test "v7 migration preserves fingerprints and adds current derived schemas" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{ .path = "/v7.wav", .relative_path = "v7.wav", .name = "v7.wav", .search_text = "v7 wav", .duration_ms = 1, .content_hash = 71, .file_size = 1, .mtime_ns = 1 }};
    try db.applyFolderIndex(1, &files);
    const file_id: i32 = @intCast((try db.inspectFile("v7.wav")).?.id);
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm("legacy-fingerprint-v7");
    const landmarks = [_]fingerprint.Landmark{ .{ .hash = 1, .frame = 1 }, .{ .hash = 2, .frame = 2 }, .{ .hash = 3, .frame = 3 }, .{ .hash = 4, .frame = 4 }, .{ .hash = 5, .frame = 5 }, .{ .hash = 6, .frame = 6 } };
    const blob = try fingerprint.serialize(allocator, &landmarks);
    defer allocator.free(blob);
    const selected = try fingerprint.selectors(allocator, &landmarks);
    defer allocator.free(selected);
    try db.fingerprints.upsertFingerprint(algorithm_id, file_id, 71, blob, selected);
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ @import("schema_optimizations.zig").dropForTests);
    try rawExec(fixture.db_path, "DROP TRIGGER waveform_analysis_source_changed;DROP TRIGGER waveform_files_ai;DROP TRIGGER waveform_tier_rescan_au;DROP TRIGGER waveform_claim_source_changed;DROP TRIGGER waveform_claim_file_ad;DROP TABLE waveform_failures;DROP TABLE waveform_cache_state;DROP TABLE waveform_tiers;DROP TABLE waveform_analyses;DROP TRIGGER acoustic_edges_ai;DROP TRIGGER acoustic_edges_ad;DROP TABLE acoustic_group_state;DROP TABLE acoustic_groups;DROP TABLE acoustic_edges;PRAGMA user_version=7;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    var stored = (try db.fingerprints.loadFingerprint(allocator, algorithm_id, file_id)).?;
    defer stored.deinit(allocator);
    try std.testing.expectEqual(blob.len, stored.landmarks.len);
    try db.fingerprints.rebuildAcousticGroups(allocator, algorithm_id);
    try std.testing.expectEqual(@as(u32, 1), (try db.fingerprints.acousticGroupInfo(algorithm_id, file_id)).?.member_count);
}

test "v8 migration preserves legacy waveform and adds current derived schemas" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{ .path = "/v8.wav", .relative_path = "v8.wav", .name = "v8.wav", .search_text = "v8 wav", .duration_ms = 1, .content_hash = 8, .file_size = 8, .mtime_ns = 8 }};
    try db.applyFolderIndex(8, &files);
    try support.legacy_waveforms.saveWaveform(files[0].path, &.{ 0.25, 0.5 });
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ @import("schema_optimizations.zig").dropForTests);
    try rawExec(fixture.db_path, "DROP TRIGGER waveform_analysis_source_changed;DROP TRIGGER waveform_files_ai;DROP TRIGGER waveform_tier_rescan_au;DROP TRIGGER waveform_claim_source_changed;DROP TRIGGER waveform_claim_file_ad;DROP TABLE waveform_failures;DROP TABLE waveform_cache_state;DROP TABLE waveform_tiers;DROP TABLE waveform_analyses;PRAGMA user_version=8;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    const legacy = (try support.legacy_waveforms.getWaveform(files[0].path)).?;
    defer allocator.free(legacy);
    try std.testing.expectEqualSlices(f32, &.{ 0.25, 0.5 }, legacy);
    try support.legacy_waveforms.saveWaveformCacheBlob(files[0].path, "WWF2");
    try std.testing.expectEqual(@as(?usize, 4), try support.legacy_waveforms.waveformCacheBlobSize(files[0].path, 1024));
}

test "v9 migration invalidates legacy analysis and adds current derived schemas" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{ .path = "/v9.wav", .relative_path = "v9.wav", .name = "v9.wav", .search_text = "v9 wav", .duration_ms = 1, .content_hash = 9, .file_size = 9, .mtime_ns = 9 }};
    try db.applyFolderIndex(9, &files);
    try support.legacy_waveforms.saveWaveformCacheBlob(files[0].path, "WWF2-old");
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ @import("schema_optimizations.zig").dropForTests);
    try rawExec(fixture.db_path, "DROP TRIGGER waveform_analysis_source_changed;DROP TRIGGER waveform_files_ai;DROP TRIGGER waveform_tier_rescan_au;DROP TRIGGER waveform_claim_source_changed;DROP TRIGGER waveform_claim_file_ad;DROP TABLE waveform_failures;DROP TABLE waveform_cache_state;DROP TABLE waveform_tiers;CREATE TRIGGER waveform_analysis_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files BEGIN DELETE FROM waveform_analyses WHERE file_id=new.id; END;PRAGMA user_version=9;");
    try openFixture(&fixture);
    try std.testing.expectEqual(db.SCHEMA_VERSION, try db.schemaVersion());
    try std.testing.expectEqual(@as(?usize, null), try support.legacy_waveforms.waveformCacheBlobSize(files[0].path, 1024));
    const status = try db.waveforms.waveformCacheStatus();
    try std.testing.expectEqual(@as(i64, 1), status.pending_count);
    try std.testing.expectEqual(@as(i64, 256 * 1024 * 1024), status.detailed_budget_bytes);
}

test "early development v10 failure rows and claim columns upgrade safely" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try openFixture(&fixture);
    const files = [_]db.ScannedFile{.{ .path = "/dev10.wav", .relative_path = "dev10.wav", .name = "dev10.wav", .search_text = "dev10 wav", .duration_ms = 1, .content_hash = 10, .file_size = 100, .mtime_ns = 200 }};
    try db.applyFolderIndex(10, &files);
    db.close();
    try rawExec(fixture.db_path, @import("selects.zig").dropForTests ++ @import("category_schema.zig").dropForTests ++ @import("metadata_schema.zig").dropForTests ++ @import("storage_schema.zig").dropForTests ++ @import("refinement_schema.zig").dropForTests ++ @import("schema_optimizations.zig").dropForTests ++ db.DROP_QUANTIZED_INDEX_SQL ++ "PRAGMA user_version=10;");
    try rawExec(fixture.db_path, "DROP TRIGGER waveform_claim_source_changed;DROP TRIGGER waveform_claim_file_ad;" ++
        "DROP TRIGGER waveform_analysis_source_changed;" ++
        "CREATE TRIGGER waveform_analysis_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files BEGIN DELETE FROM waveform_analyses WHERE file_id=new.id;DELETE FROM waveform_tiers WHERE file_id=new.id;DELETE FROM waveform_failures WHERE file_id=new.id;UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1;END;" ++
        "ALTER TABLE waveform_cache_state DROP COLUMN waveform_claimed_file_id;" ++
        "ALTER TABLE waveform_cache_state DROP COLUMN waveform_claim_token;" ++
        "ALTER TABLE waveform_cache_state DROP COLUMN waveform_claim_until_ns;" ++
        "ALTER TABLE waveform_failures DROP COLUMN source_file_size;" ++
        "ALTER TABLE waveform_failures DROP COLUMN source_mtime_ns;" ++
        "INSERT INTO waveform_failures(file_id,source_content_hash,permanent,attempt_count,retry_after_ns,detail) VALUES(1,10,1,1,0,'legacy');" ++
        "UPDATE waveform_cache_state SET universal_scan_complete=1 WHERE singleton=1;");
    try openFixture(&fixture);
    const status = try db.waveforms.waveformCacheStatus();
    try std.testing.expectEqual(@as(i64, 0), status.failed_count);
    try std.testing.expectEqual(@as(i64, 1), status.pending_count);
    var claim = std.mem.zeroes(main_c.WSWaveformWorkClaim);
    claim.struct_size = @sizeOf(main_c.WSWaveformWorkClaim);
    try std.testing.expectEqual(@as(c_int, 1), main_c.ws_waveform_work_claim_v2(&claim));
    try std.testing.expectEqual(@as(c_int, 1), claim.file_id);
}

test "v3 migration directly to current schema preserves id waveform and content hash" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try rawExec(fixture.db_path, "CREATE TABLE files(" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT,folder_id INTEGER NOT NULL,path TEXT NOT NULL UNIQUE," ++
        "relative_path TEXT NOT NULL DEFAULT '',name TEXT NOT NULL,search_text TEXT NOT NULL DEFAULT ''," ++
        "duration_ms INTEGER DEFAULT 0,content_hash INTEGER DEFAULT 0,waveform BLOB);" ++
        "INSERT INTO files(id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform) " ++
        "VALUES(42,7,'/old/Impact.wav','Impact.wav','Impact.wav','impact wav',1000,987654,X'0000803F');" ++
        // Synchronization trigger names may already exist in intermediate or
        // downstream v3 databases and must not make migration destructive.
        "CREATE TRIGGER files_ai AFTER INSERT ON files BEGIN SELECT 1; END;" ++
        "CREATE TRIGGER files_ad AFTER DELETE ON files BEGIN SELECT 1; END;" ++
        "CREATE TRIGGER files_au AFTER UPDATE ON files BEGIN SELECT 1; END;" ++
        "PRAGMA user_version=3;");
    try openFixture(&fixture);
    const info = (try db.inspectFile("Impact.wav")).?;
    try std.testing.expectEqual(@as(i64, 42), info.id);
    try std.testing.expectEqual(@as(i64, 987654), info.content_hash);
    try std.testing.expect(info.has_waveform);
    try std.testing.expectEqual(@as(i64, -1), info.file_size);
    try std.testing.expect(try db.waveforms.refreshLegacyWaveformIdentity(42, 987654, 123, 456));
    const refreshed = (try db.inspectFile("Impact.wav")).?;
    try std.testing.expectEqual(@as(i64, 123), refreshed.file_size);
    try std.testing.expectEqual(@as(i64, 456), refreshed.mtime_ns);
    const legacy_waveform = (try support.legacy_waveforms.getWaveform("/old/Impact.wav")).?;
    defer allocator.free(legacy_waveform);
    try std.testing.expectEqual(@as(f32, 1.0), legacy_waveform[0]);
}
