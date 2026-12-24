//! Catalog schema creation, the one-step-per-schema-bump migration chain and
//! restore-schema validation. Callers hold `db.mutex`.
const std = @import("std");
const db = @import("db.zig");
const c = db.c;
const DROP_QUANTIZED_INDEX_SQL = db.DROP_QUANTIZED_INDEX_SQL;
const QUANTIZED_INDEX_SQL = db.QUANTIZED_INDEX_SQL;
const SCHEMA_VERSION = db.SCHEMA_VERSION;
const category_schema = @import("category_schema.zig");
const close = db.close;
const execLocked = db.execLocked;
const handleLocked = db.handleLocked;
const metadata_schema = @import("metadata_schema.zig");
const move_schema = @import("move_schema.zig");
const open = db.open;
const optimization_schema = @import("schema_optimizations.zig");
const prepareLocked = db.prepareLocked;
const prepareOn = db.prepareOn;
const refinement_schema = @import("refinement_schema.zig");
const schemaVersion = db.schemaVersion;
const search_page = @import("search_page.zig");
const selects = @import("selects.zig");
const semantic_blocks = @import("semantic_blocks.zig");
const shared_tags = @import("shared_tags.zig");
const storage_schema = @import("storage_schema.zig");
const userVersionLocked = db.userVersionLocked;

/// One schema upgrade, applied by `migrateLocked` in order. Released schemas
/// before 10 share one step that recreates their derived tables.
const MigrationStep = struct {
    from: []const i32,
    to: i32,
    apply: *const fn (version: i32) anyerror!void,
};

const migration_steps = [_]MigrationStep{
    .{ .from = &.{ 0, 3, 4, 5, 6, 7, 8, 9 }, .to = 11, .apply = migrateLegacyLocked },
    .{ .from = &.{10}, .to = 11, .apply = migrate10Locked },
    .{ .from = &.{11}, .to = 12, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(optimization_schema.create);
        }
    }.apply },
    .{ .from = &.{12}, .to = 13, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(refinement_schema.create);
        }
    }.apply },
    .{ .from = &.{13}, .to = 14, .apply = struct {
        fn apply(_: i32) !void {
            try addStorageColumnLocked("files", "identity_kind", "ALTER TABLE files ADD COLUMN identity_kind INTEGER NOT NULL DEFAULT 0 CHECK(identity_kind IN(0,1,2,3));");
            try addStorageColumnLocked("files", "hash_algorithm", "ALTER TABLE files ADD COLUMN hash_algorithm INTEGER NOT NULL DEFAULT 0 CHECK(hash_algorithm IN(0,1));");
            try addStorageColumnLocked("file_fingerprints", "storage_version", "ALTER TABLE file_fingerprints ADD COLUMN storage_version INTEGER NOT NULL DEFAULT 0 CHECK(storage_version IN(0,1));");
            try execLocked(storage_schema.create);
        }
    }.apply },
    .{ .from = &.{14}, .to = 15, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(move_schema.create);
        }
    }.apply },
    .{ .from = &.{15}, .to = 16, .apply = struct {
        fn apply(_: i32) !void {
            try addStorageColumnLocked("files", "description", "ALTER TABLE files ADD COLUMN description TEXT NOT NULL DEFAULT '';");
            try execLocked(metadata_schema.create);
            try execLocked(metadata_schema.rebuild);
        }
    }.apply },
    .{ .from = &.{16}, .to = 17, .apply = struct {
        fn apply(_: i32) !void {
            try addStorageColumnLocked("files", "ucs_id", "ALTER TABLE files ADD COLUMN ucs_id INTEGER CHECK(ucs_id>=0 AND ucs_id<753);");
            try addStorageColumnLocked("file_audio_metadata", "extraction_version", "ALTER TABLE file_audio_metadata ADD COLUMN extraction_version INTEGER NOT NULL DEFAULT 1;");
            try execLocked(category_schema.create);
        }
    }.apply },
    .{ .from = &.{17}, .to = 18, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(selects.schema);
        }
    }.apply },
    .{ .from = &.{18}, .to = 19, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(semantic_blocks.create);
        }
    }.apply },
    .{ .from = &.{19}, .to = 20, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(DROP_DUPLICATE_WAVEFORM_LRU_SQL);
        }
    }.apply },
    .{ .from = &.{20}, .to = 21, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(refinement_schema.dropForTests ++ refinement_schema.create);
        }
    }.apply },
    .{ .from = &.{21}, .to = 22, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(search_page.schema);
        }
    }.apply },
    .{ .from = &.{22}, .to = 23, .apply = struct {
        fn apply(_: i32) !void {
            try execLocked(shared_tags.schema);
        }
    }.apply },
};

/// Schema 20 drops schema 12's copy of `idx_waveform_tiers_detail_lru`, which
/// doubled index maintenance on every detailed waveform write.
const DROP_DUPLICATE_WAVEFORM_LRU_SQL = "DROP INDEX IF EXISTS idx_waveform_detailed_lru;";

comptime {
    // Every chain ends at the current schema; add a step when bumping it.
    for (migration_steps) |step| std.debug.assert(step.to <= SCHEMA_VERSION);
    std.debug.assert(migration_steps[migration_steps.len - 1].to == SCHEMA_VERSION);
}

fn migrationStep(version: i32) ?MigrationStep {
    for (migration_steps) |step| {
        if (std.mem.indexOfScalar(i32, step.from, version) != null) return step;
    }
    return null;
}

/// Upgrades the catalog to `SCHEMA_VERSION` in one transaction, validating
/// the result before commit; any failure leaves the original schema.
pub fn migrateLocked() !void {
    var version = try userVersionLocked();
    if (version > SCHEMA_VERSION) return error.FutureSchemaVersion;
    if (version == SCHEMA_VERSION) return validateRestoreSchema(try handleLocked(), version, true);
    if (migrationStep(version) == null) return error.UnsupportedSchemaVersion;
    try execLocked("BEGIN IMMEDIATE;");
    errdefer execLocked("ROLLBACK;") catch {};
    while (version < SCHEMA_VERSION) {
        const step = migrationStep(version) orelse return error.UnsupportedSchemaVersion;
        try step.apply(version);
        version = step.to;
    }
    try execLocked(std.fmt.comptimePrint("PRAGMA user_version={d};", .{SCHEMA_VERSION}));
    try validateRestoreSchema(try handleLocked(), SCHEMA_VERSION, true);
    try execLocked("COMMIT;");
}

/// Released schemas 0 and 3–9: create or recreate every table through v11.
fn migrateLegacyLocked(version: i32) !void {
    if (version == 0) {
        try execLocked("CREATE TABLE files (" ++
            "id INTEGER PRIMARY KEY AUTOINCREMENT," ++
            "folder_id INTEGER NOT NULL," ++
            "path TEXT NOT NULL UNIQUE," ++
            "relative_path TEXT NOT NULL DEFAULT ''," ++
            "name TEXT NOT NULL," ++
            "search_text TEXT NOT NULL DEFAULT ''," ++
            "duration_ms INTEGER NOT NULL DEFAULT 0," ++
            "content_hash INTEGER NOT NULL DEFAULT 0," ++
            "waveform BLOB," ++
            "file_size INTEGER NOT NULL DEFAULT -1," ++
            "mtime_ns INTEGER NOT NULL DEFAULT -1" ++
            ");");
        try createDerivedSchemaLocked();
    } else if (version == 3) {
        // v3's canonical rows remain in place. Drop any synchronization
        // triggers first: triggers attached to files survive dropping FTS tables.
        try execLocked("DROP TRIGGER IF EXISTS files_ai;");
        try execLocked("DROP TRIGGER IF EXISTS files_ad;");
        try execLocked("DROP TRIGGER IF EXISTS files_au;");
        try execLocked("DROP TABLE IF EXISTS files_fts;");
        try execLocked("DROP TABLE IF EXISTS files_trigram;");
        try execLocked("ALTER TABLE files ADD COLUMN file_size INTEGER NOT NULL DEFAULT -1;");
        try execLocked("ALTER TABLE files ADD COLUMN mtime_ns INTEGER NOT NULL DEFAULT -1;");
        try createDerivedSchemaLocked();
    }

    // Each of these tables arrived in the version named here.
    if (version < 5) try createSemanticSchemaLocked();
    if (version < 6) try createFailureSchemaLocked();
    if (version < 7) try createFingerprintSchemaLocked();
    if (version < 8) try createAcousticGroupSchemaLocked();
    if (version < 9) try createWaveformAnalysisSchemaLocked();
    try createWaveformTierSchemaLocked();
    try execLocked("DELETE FROM waveform_analyses;");
    try execLocked(QUANTIZED_INDEX_SQL);
}

fn migrate10Locked(_: i32) !void {
    // Development schema-v10 databases created before the resumable cursor
    // was added are upgraded in place.
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN universal_cursor_file_id INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN universal_scan_complete INTEGER NOT NULL DEFAULT 0 CHECK(universal_scan_complete IN (0,1));") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN waveform_claimed_file_id INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN waveform_claim_token INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_cache_state ADD COLUMN waveform_claim_until_ns INTEGER NOT NULL DEFAULT 0;") catch {};
    execLocked("ALTER TABLE waveform_failures ADD COLUMN source_file_size INTEGER NOT NULL DEFAULT -1;") catch {};
    execLocked("ALTER TABLE waveform_failures ADD COLUMN source_mtime_ns INTEGER NOT NULL DEFAULT -1;") catch {};
    // Early development-v10 failures lacked complete identity. They cannot
    // safely block or be updated as current-source failures, so reclaim them.
    try execLocked("UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1 AND EXISTS(SELECT 1 FROM waveform_failures WHERE source_file_size<0 OR source_mtime_ns<0);");
    try execLocked("DELETE FROM waveform_failures WHERE source_file_size<0 OR source_mtime_ns<0;");
    execLocked("CREATE TRIGGER IF NOT EXISTS waveform_files_ai AFTER INSERT ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;") catch {};
    execLocked("CREATE TRIGGER IF NOT EXISTS waveform_tier_rescan_au AFTER UPDATE OF file_size,mtime_ns,content_hash ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;") catch {};
    execLocked("DROP TRIGGER IF EXISTS waveform_claim_source_changed;") catch {};
    execLocked("CREATE TRIGGER waveform_claim_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files WHEN (old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash) AND NOT ((old.file_size<0 OR old.mtime_ns<0) AND old.content_hash=new.content_hash) BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=new.id; END;") catch {};
    execLocked("CREATE TRIGGER IF NOT EXISTS waveform_claim_file_ad AFTER DELETE ON files BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=old.id; END;") catch {};
    try execLocked(QUANTIZED_INDEX_SQL);
}

fn addStorageColumnLocked(comptime table: []const u8, comptime name: []const u8, sql: [*:0]const u8) !void {
    var stmt: ?*c.sqlite3_stmt = null;
    const rc = c.sqlite3_prepare_v2(try handleLocked(), "SELECT " ++ name ++ " FROM " ++ table ++ " LIMIT 0", -1, &stmt, null);
    defer if (stmt) |value| {
        _ = c.sqlite3_finalize(value);
    };
    if (rc == c.SQLITE_OK) return;
    if (rc != c.SQLITE_ERROR) return error.PrepareFailed;
    try execLocked(sql);
}

fn createDerivedSchemaLocked() !void {
    try execLocked("CREATE UNIQUE INDEX IF NOT EXISTS idx_files_folder_relative ON files(folder_id, relative_path);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_folder_name ON files(folder_id, name COLLATE NOCASE);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_name ON files(name COLLATE NOCASE);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_folder_duration ON files(folder_id, duration_ms);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_duration ON files(duration_ms);");
    try execLocked("CREATE INDEX IF NOT EXISTS idx_files_hash ON files(content_hash);");

    try execLocked("CREATE VIRTUAL TABLE files_fts USING fts5(" ++
        "search_text, name, content='files', content_rowid='id'," ++
        "tokenize='unicode61 remove_diacritics 1'" ++
        ");");
    try execLocked("CREATE VIRTUAL TABLE files_trigram USING fts5(" ++
        "search_text, content='files', content_rowid='id', tokenize='trigram'" ++
        ");");
    try execLocked("CREATE TRIGGER files_ai AFTER INSERT ON files BEGIN " ++
        "INSERT INTO files_fts(rowid,search_text,name) VALUES(new.id,new.search_text,new.name);" ++
        "INSERT INTO files_trigram(rowid,search_text) VALUES(new.id,new.search_text);" ++
        "END;");
    try execLocked("CREATE TRIGGER files_ad AFTER DELETE ON files BEGIN " ++
        "INSERT INTO files_fts(files_fts,rowid,search_text,name) VALUES('delete',old.id,old.search_text,old.name);" ++
        "INSERT INTO files_trigram(files_trigram,rowid,search_text) VALUES('delete',old.id,old.search_text);" ++
        "END;");
    try execLocked("CREATE TRIGGER files_au AFTER UPDATE OF search_text,name ON files BEGIN " ++
        "INSERT INTO files_fts(files_fts,rowid,search_text,name) VALUES('delete',old.id,old.search_text,old.name);" ++
        "INSERT INTO files_fts(rowid,search_text,name) VALUES(new.id,new.search_text,new.name);" ++
        "INSERT INTO files_trigram(files_trigram,rowid,search_text) VALUES('delete',old.id,old.search_text);" ++
        "INSERT INTO files_trigram(rowid,search_text) VALUES(new.id,new.search_text);" ++
        "END;");
    try execLocked("INSERT INTO files_fts(files_fts) VALUES('rebuild');");
    try execLocked("INSERT INTO files_trigram(files_trigram) VALUES('rebuild');");
}

fn createFingerprintSchemaLocked() !void {
    try execLocked("CREATE TABLE fingerprint_algorithms (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT," ++
        "algorithm_key TEXT NOT NULL UNIQUE" ++
        ");");
    try execLocked("CREATE TABLE file_fingerprints (" ++
        "algorithm_id INTEGER NOT NULL REFERENCES fingerprint_algorithms(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "token_count INTEGER NOT NULL CHECK(token_count>=0)," ++
        "landmarks BLOB NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id)" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE TABLE fingerprint_postings (" ++
        "algorithm_id INTEGER NOT NULL," ++
        "token_hash INTEGER NOT NULL," ++
        "file_id INTEGER NOT NULL," ++
        "PRIMARY KEY(algorithm_id,token_hash,file_id)," ++
        "FOREIGN KEY(algorithm_id,file_id) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_fingerprint_postings_file ON fingerprint_postings(algorithm_id,file_id);");
    try execLocked("CREATE TABLE fingerprint_failures (" ++
        "algorithm_id INTEGER NOT NULL REFERENCES fingerprint_algorithms(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "error_code TEXT NOT NULL," ++
        "detail TEXT NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id)" ++
        ") WITHOUT ROWID;");
}

fn createAcousticGroupSchemaLocked() !void {
    try execLocked("CREATE TABLE acoustic_edges (" ++
        "algorithm_id INTEGER NOT NULL," ++
        "file_id_a INTEGER NOT NULL," ++
        "file_id_b INTEGER NOT NULL," ++
        "score_ppm INTEGER NOT NULL," ++
        "aligned INTEGER NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id_a,file_id_b)," ++
        "CHECK(file_id_a<file_id_b)," ++
        "FOREIGN KEY(algorithm_id,file_id_a) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE," ++
        "FOREIGN KEY(algorithm_id,file_id_b) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_acoustic_edges_b ON acoustic_edges(algorithm_id,file_id_b,file_id_a);");
    try execLocked("CREATE TABLE acoustic_groups (" ++
        "algorithm_id INTEGER NOT NULL," ++
        "file_id INTEGER NOT NULL," ++
        "group_id INTEGER NOT NULL," ++
        "member_count INTEGER NOT NULL," ++
        "confidence_ppm INTEGER NOT NULL," ++
        "PRIMARY KEY(algorithm_id,file_id)," ++
        "FOREIGN KEY(algorithm_id,file_id) REFERENCES file_fingerprints(algorithm_id,file_id) ON DELETE CASCADE" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_acoustic_groups_group ON acoustic_groups(algorithm_id,group_id,file_id);");
    try execLocked("CREATE TABLE acoustic_group_state (algorithm_id INTEGER PRIMARY KEY REFERENCES fingerprint_algorithms(id) ON DELETE CASCADE,dirty INTEGER NOT NULL CHECK(dirty IN (0,1))) WITHOUT ROWID;");
    try execLocked("INSERT INTO acoustic_group_state(algorithm_id,dirty) SELECT id,0 FROM fingerprint_algorithms;");
    try execLocked("CREATE TRIGGER acoustic_edges_ai AFTER INSERT ON acoustic_edges BEGIN INSERT INTO acoustic_group_state(algorithm_id,dirty) VALUES(new.algorithm_id,1) ON CONFLICT(algorithm_id) DO UPDATE SET dirty=1; END;");
    try execLocked("CREATE TRIGGER acoustic_edges_ad AFTER DELETE ON acoustic_edges BEGIN INSERT INTO acoustic_group_state(algorithm_id,dirty) VALUES(old.algorithm_id,1) ON CONFLICT(algorithm_id) DO UPDATE SET dirty=1; END;");
    try execLocked("INSERT INTO acoustic_groups(algorithm_id,file_id,group_id,member_count,confidence_ppm) SELECT algorithm_id,file_id,file_id,1,0 FROM file_fingerprints;");
}

fn createWaveformAnalysisSchemaLocked() !void {
    try execLocked("CREATE TABLE waveform_analyses (" ++
        "file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE," ++
        "blob BLOB NOT NULL" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE TRIGGER waveform_analysis_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files " ++
        "WHEN old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash BEGIN " ++
        "DELETE FROM waveform_analyses WHERE file_id=new.id; END;");
}

fn createWaveformTierSchemaLocked() !void {
    try execLocked("DROP TRIGGER IF EXISTS waveform_analysis_source_changed;");
    try execLocked("CREATE TABLE waveform_tiers (" ++
        "file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "source_file_size INTEGER NOT NULL," ++
        "source_mtime_ns INTEGER NOT NULL," ++
        "codec_version INTEGER NOT NULL," ++
        "universal_blob BLOB NOT NULL," ++
        "universal_bytes INTEGER NOT NULL CHECK(universal_bytes>0 AND universal_bytes=length(universal_blob))," ++
        "detailed_blob BLOB," ++
        "detailed_bytes INTEGER NOT NULL DEFAULT 0 CHECK((detailed_blob IS NULL AND detailed_bytes=0) OR (detailed_blob IS NOT NULL AND detailed_bytes=length(detailed_blob)))," ++
        "detailed_access_ns INTEGER NOT NULL DEFAULT 0" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_waveform_tiers_detail_lru ON waveform_tiers(detailed_access_ns,file_id) WHERE detailed_blob IS NOT NULL;");
    try execLocked("CREATE TABLE waveform_cache_state (" ++
        "singleton INTEGER PRIMARY KEY CHECK(singleton=1)," ++
        "detailed_budget_bytes INTEGER NOT NULL CHECK(detailed_budget_bytes>=0 AND detailed_budget_bytes<=536870912)," ++
        "universal_cursor_file_id INTEGER NOT NULL DEFAULT 0," ++
        "universal_scan_complete INTEGER NOT NULL DEFAULT 0 CHECK(universal_scan_complete IN (0,1))," ++
        "waveform_claimed_file_id INTEGER NOT NULL DEFAULT 0," ++
        "waveform_claim_token INTEGER NOT NULL DEFAULT 0," ++
        "waveform_claim_until_ns INTEGER NOT NULL DEFAULT 0" ++
        ") WITHOUT ROWID;");
    try execLocked("INSERT INTO waveform_cache_state(singleton,detailed_budget_bytes,universal_cursor_file_id,universal_scan_complete,waveform_claimed_file_id,waveform_claim_token,waveform_claim_until_ns) VALUES(1,268435456,0,0,0,0,0);");
    try execLocked("CREATE TABLE waveform_failures (" ++
        "file_id INTEGER PRIMARY KEY REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "source_file_size INTEGER NOT NULL," ++
        "source_mtime_ns INTEGER NOT NULL," ++
        "permanent INTEGER NOT NULL CHECK(permanent IN (0,1))," ++
        "attempt_count INTEGER NOT NULL DEFAULT 1 CHECK(attempt_count>0)," ++
        "retry_after_ns INTEGER NOT NULL DEFAULT 0," ++
        "detail TEXT NOT NULL DEFAULT ''" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE TRIGGER waveform_analysis_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files " ++
        "WHEN old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash BEGIN " ++
        "DELETE FROM waveform_analyses WHERE file_id=new.id; " ++
        "DELETE FROM waveform_tiers WHERE file_id=new.id; " ++
        "DELETE FROM waveform_failures WHERE file_id=new.id; " ++
        "UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER waveform_files_ai AFTER INSERT ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER waveform_tier_rescan_au AFTER UPDATE OF file_size,mtime_ns,content_hash ON files BEGIN UPDATE waveform_cache_state SET universal_scan_complete=0 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER waveform_claim_source_changed AFTER UPDATE OF file_size,mtime_ns,content_hash ON files WHEN (old.file_size!=new.file_size OR old.mtime_ns!=new.mtime_ns OR old.content_hash!=new.content_hash) AND NOT ((old.file_size<0 OR old.mtime_ns<0) AND old.content_hash=new.content_hash) BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=new.id; END;");
    try execLocked("CREATE TRIGGER waveform_claim_file_ad AFTER DELETE ON files BEGIN UPDATE waveform_cache_state SET waveform_claimed_file_id=0,waveform_claim_token=0,waveform_claim_until_ns=0 WHERE singleton=1 AND waveform_claimed_file_id=old.id; END;");
}

fn createFailureSchemaLocked() !void {
    try execLocked("CREATE TABLE embedding_failures (" ++
        "model_id INTEGER NOT NULL REFERENCES embedding_models(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "error_code TEXT NOT NULL," ++
        "detail TEXT NOT NULL," ++
        "PRIMARY KEY(model_id,file_id)" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_embedding_failures_file ON embedding_failures(file_id);");
}

fn createSemanticSchemaLocked() !void {
    try execLocked("CREATE TABLE embedding_models (" ++
        "id INTEGER PRIMARY KEY AUTOINCREMENT," ++
        "model_key TEXT NOT NULL UNIQUE," ++
        "dimension INTEGER NOT NULL CHECK(dimension>0 AND dimension<=65536)," ++
        "vector_format TEXT NOT NULL" ++
        ");");
    try execLocked("CREATE TABLE file_embeddings (" ++
        "model_id INTEGER NOT NULL REFERENCES embedding_models(id) ON DELETE CASCADE," ++
        "file_id INTEGER NOT NULL REFERENCES files(id) ON DELETE CASCADE," ++
        "source_content_hash INTEGER NOT NULL," ++
        "vector BLOB NOT NULL," ++
        "PRIMARY KEY(model_id,file_id)" ++
        ") WITHOUT ROWID;");
    try execLocked("CREATE INDEX idx_file_embeddings_file ON file_embeddings(file_id);");
    try execLocked("CREATE TABLE semantic_state (" ++
        "singleton INTEGER PRIMARY KEY CHECK(singleton=1)," ++
        "active_model_id INTEGER REFERENCES embedding_models(id) ON DELETE SET NULL," ++
        "generation INTEGER NOT NULL DEFAULT 0" ++
        ");");
    try execLocked("INSERT INTO semantic_state(singleton,active_model_id,generation) VALUES(1,NULL,0);");
    try execLocked("CREATE TRIGGER file_embeddings_ai AFTER INSERT ON file_embeddings BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER file_embeddings_ad AFTER DELETE ON file_embeddings BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER file_embeddings_au AFTER UPDATE ON file_embeddings BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
    try execLocked("CREATE TRIGGER embedding_models_ad AFTER DELETE ON embedding_models BEGIN " ++
        "UPDATE semantic_state SET generation=generation+1 WHERE singleton=1; END;");
}

pub fn validateRestoreSchema(handle: *c.sqlite3, version: i32, canonical: bool) !void {
    const table_sql: [*:0]const u8 = switch (version) {
        3 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='files'",
        4 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram')",
        5 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state')",
        6 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures')",
        7 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures')",
        8 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state')",
        9 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses')",
        10 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures')",
        11 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8')",
        12 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8','file_search_keys','files_vocab','catalog_stats','fingerprint_df')",
        13, 14, 15, 16, 17, 18 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8','file_search_keys','files_vocab','catalog_stats','fingerprint_df','pending_embeddings','pending_fingerprints')",
        19, 20, 21, 22, 23 => "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','files_fts','files_trigram','embedding_models','file_embeddings','semantic_state','embedding_failures','fingerprint_algorithms','file_fingerprints','fingerprint_postings','fingerprint_failures','acoustic_edges','acoustic_groups','acoustic_group_state','waveform_analyses','waveform_tiers','waveform_cache_state','waveform_failures','semantic_sq8','file_search_keys','files_vocab','catalog_stats','fingerprint_df','pending_embeddings','pending_fingerprints','semantic_sq8_blocks','semantic_sq8_dirty')",
        else => return error.UnsupportedSchemaVersion,
    };
    const expected_tables: c_int = switch (version) {
        3 => 1,
        4 => 3,
        5 => 6,
        6 => 7,
        7 => 11,
        8 => 14,
        9 => 15,
        10 => 18,
        11 => 19,
        12 => 23,
        13, 14, 15, 16, 17, 18 => 25,
        19, 20, 21, 22, 23 => 27,
        else => unreachable,
    };
    var tables: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, table_sql, -1, &tables, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
    defer _ = c.sqlite3_finalize(tables);
    if (c.sqlite3_step(tables) != c.SQLITE_ROW or c.sqlite3_column_int(tables, 0) != expected_tables) return error.InvalidBackupSchema;
    const file_contract = if (version == 3)
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform FROM files LIMIT 0"
    else if (version >= 16)
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform,file_size,mtime_ns,identity_kind,hash_algorithm,description FROM files LIMIT 0"
    else if (version >= 14)
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform,file_size,mtime_ns,identity_kind,hash_algorithm FROM files LIMIT 0"
    else
        "SELECT id,folder_id,path,relative_path,name,search_text,duration_ms,content_hash,waveform,file_size,mtime_ns FROM files LIMIT 0";
    var contract: ?*c.sqlite3_stmt = null;
    if (c.sqlite3_prepare_v2(handle, file_contract, -1, &contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
    _ = c.sqlite3_finalize(contract);
    if (version >= 23) {
        const shared = try prepareOn(handle, shared_tags.contract);
        _ = c.sqlite3_finalize(shared);
    }
    if (version >= 18) {
        const user_sources = try prepareOn(handle, "SELECT id,file_id,path,file_size,mtime_ns,content_hash,identity_kind,hash_algorithm,sha256,favourite FROM user_sources LIMIT 0");
        defer _ = c.sqlite3_finalize(user_sources);
        const tags = try prepareOn(handle, "SELECT source_id,name FROM user_tags LIMIT 0");
        defer _ = c.sqlite3_finalize(tags);
        const members = try prepareOn(handle, "SELECT source_id,name,start_ms,end_ms FROM user_collections LIMIT 0");
        defer _ = c.sqlite3_finalize(members);
        const state = try prepareOn(handle, "SELECT legacy_seeded FROM user_selects_state WHERE singleton=1");
        defer _ = c.sqlite3_finalize(state);
        if (c.sqlite3_step(state) != c.SQLITE_ROW) return error.InvalidBackupSchema;
    }
    if (version >= 17) {
        const category = try prepareOn(handle, "SELECT ucs_id FROM files LIMIT 0");
        defer _ = c.sqlite3_finalize(category);
        const extraction = try prepareOn(handle, "SELECT extraction_version FROM file_audio_metadata LIMIT 0");
        defer _ = c.sqlite3_finalize(extraction);
    }
    if (version >= 16) {
        const metadata = try prepareOn(handle, "SELECT file_id,channels,sample_rate,bit_depth,encoding,limited FROM file_audio_metadata LIMIT 0");
        defer _ = c.sqlite3_finalize(metadata);
        const descriptions = try prepareOn(handle, "SELECT description FROM files_fts LIMIT 0");
        defer _ = c.sqlite3_finalize(descriptions);
        const valid = try prepareOn(handle, metadata_schema.check);
        defer _ = c.sqlite3_finalize(valid);
        if (c.sqlite3_step(valid) != c.SQLITE_ROW or c.sqlite3_column_int64(valid, 0) != 0) return error.InvalidBackupSchema;
        const triggers = try prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('audio_metadata_source_au','audio_description_au')");
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 2) return error.InvalidBackupSchema;
    }
    if (version >= 15) {
        const proofs = try prepareOn(handle, "SELECT file_id,sha256 FROM file_move_identities LIMIT 0");
        defer _ = c.sqlite3_finalize(proofs);
        const valid = try prepareOn(handle, move_schema.check);
        defer _ = c.sqlite3_finalize(valid);
        if (c.sqlite3_step(valid) != c.SQLITE_ROW or c.sqlite3_column_int64(valid, 0) != 0) return error.InvalidBackupSchema;
        const trigger = try prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE name='file_move_identity_source_au' AND type='trigger'");
        defer _ = c.sqlite3_finalize(trigger);
        if (c.sqlite3_step(trigger) != c.SQLITE_ROW or c.sqlite3_column_int(trigger, 0) != 1) return error.InvalidBackupSchema;
    }
    if (version >= 14) {
        const storage = try prepareOn(handle, "SELECT storage_version FROM file_fingerprints LIMIT 0");
        defer _ = c.sqlite3_finalize(storage);
        const objects = try prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE name IN ('idx_fingerprint_storage_pending','file_identity_au','file_identity_source_au')");
        defer _ = c.sqlite3_finalize(objects);
        if (c.sqlite3_step(objects) != c.SQLITE_ROW or c.sqlite3_column_int(objects, 0) != 3) return error.InvalidBackupSchema;
    }
    if (version >= 4) {
        var triggers: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('files_ai','files_ad','files_au')", -1, &triggers, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 3) return error.InvalidBackupSchema;
    }
    if (version >= 5) {
        var semantic: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM semantic_state WHERE singleton=1", -1, &semantic, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(semantic);
        if (c.sqlite3_step(semantic) != c.SQLITE_ROW or c.sqlite3_column_int(semantic, 0) != 1) return error.InvalidBackupSchema;
        var semantic_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT m.id,m.model_key,m.dimension,m.vector_format,e.model_id,e.file_id,e.source_content_hash,e.vector,s.active_model_id,s.generation FROM embedding_models m LEFT JOIN file_embeddings e ON e.model_id=m.id JOIN semantic_state s ON s.singleton=1 LIMIT 0", -1, &semantic_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(semantic_contract);
    }
    if (version >= 7) {
        var fingerprint_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT a.algorithm_key,p.algorithm_id,p.file_id,p.source_content_hash,p.token_count,p.landmarks,x.token_hash FROM fingerprint_algorithms a LEFT JOIN file_fingerprints p ON p.algorithm_id=a.id LEFT JOIN fingerprint_postings x ON x.algorithm_id=p.algorithm_id AND x.file_id=p.file_id LIMIT 0", -1, &fingerprint_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(fingerprint_contract);
    }
    if (version >= 8) {
        var acoustic_triggers: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('acoustic_edges_ai','acoustic_edges_ad')", -1, &acoustic_triggers, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(acoustic_triggers);
        if (c.sqlite3_step(acoustic_triggers) != c.SQLITE_ROW or c.sqlite3_column_int(acoustic_triggers, 0) != 2) return error.InvalidBackupSchema;
        var group_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT e.file_id_a,e.file_id_b,e.score_ppm,e.aligned,g.group_id,g.member_count,g.confidence_ppm,s.dirty FROM acoustic_edges e LEFT JOIN acoustic_groups g ON g.algorithm_id=e.algorithm_id LEFT JOIN acoustic_group_state s ON s.algorithm_id=e.algorithm_id LIMIT 0", -1, &group_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(group_contract);
    }
    if (version >= 9) {
        var waveform_contract: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT a.file_id,a.blob FROM waveform_analyses a JOIN files f ON f.id=a.file_id LIMIT 0", -1, &waveform_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(waveform_contract);
        var waveform_trigger: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name='waveform_analysis_source_changed'", -1, &waveform_trigger, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(waveform_trigger);
        if (c.sqlite3_step(waveform_trigger) != c.SQLITE_ROW or c.sqlite3_column_int(waveform_trigger, 0) != 1) return error.InvalidBackupSchema;
    }
    if (version >= 10) {
        var tier_contract: ?*c.sqlite3_stmt = null;
        const tier_contract_sql: [*:0]const u8 = if (canonical)
            "SELECT w.file_id,w.source_content_hash,w.source_file_size,w.source_mtime_ns,w.codec_version,w.universal_blob,w.universal_bytes,w.detailed_blob,w.detailed_bytes,w.detailed_access_ns,s.detailed_budget_bytes,s.universal_cursor_file_id,s.universal_scan_complete,s.waveform_claimed_file_id,s.waveform_claim_token,s.waveform_claim_until_ns FROM waveform_tiers w CROSS JOIN waveform_cache_state s WHERE s.singleton=1 LIMIT 0"
        else
            "SELECT w.file_id,w.source_content_hash,w.source_file_size,w.source_mtime_ns,w.codec_version,w.universal_blob,w.universal_bytes,w.detailed_blob,w.detailed_bytes,w.detailed_access_ns,s.detailed_budget_bytes FROM waveform_tiers w CROSS JOIN waveform_cache_state s WHERE s.singleton=1 LIMIT 0";
        if (c.sqlite3_prepare_v2(handle, tier_contract_sql, -1, &tier_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        _ = c.sqlite3_finalize(tier_contract);
        var state: ?*c.sqlite3_stmt = null;
        if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM waveform_cache_state WHERE singleton=1", -1, &state, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(state);
        if (c.sqlite3_step(state) != c.SQLITE_ROW or c.sqlite3_column_int(state, 0) != 1) return error.InvalidBackupSchema;
        if (canonical) {
            var failure_contract: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(handle, "SELECT file_id,source_content_hash,source_file_size,source_mtime_ns,permanent,attempt_count,retry_after_ns,detail FROM waveform_failures LIMIT 0", -1, &failure_contract, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
            _ = c.sqlite3_finalize(failure_contract);
            var waveform_triggers: ?*c.sqlite3_stmt = null;
            if (c.sqlite3_prepare_v2(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('waveform_files_ai','waveform_tier_rescan_au','waveform_claim_source_changed','waveform_claim_file_ad')", -1, &waveform_triggers, null) != c.SQLITE_OK) return error.InvalidBackupSchema;
            defer _ = c.sqlite3_finalize(waveform_triggers);
            if (c.sqlite3_step(waveform_triggers) != c.SQLITE_ROW or c.sqlite3_column_int(waveform_triggers, 0) != 4) return error.InvalidBackupSchema;
        }
    }
    if (version >= 11) {
        const sq8_contract = prepareOn(handle, "SELECT model_id,file_id,source_content_hash,code FROM semantic_sq8 LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(sq8_contract);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('file_embeddings_sq8_ai','file_embeddings_sq8_au')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 2) return error.InvalidBackupSchema;
    }
    if (version >= 12) {
        const optimization_contract = prepareOn(handle, "SELECT k.name_key,k.stem_key,c.generation,c.file_count,c.universal_count,c.detailed_count,c.universal_bytes,c.detailed_bytes,c.waveform_failure_count,c.waveform_terminal_count,m.embedded_count,m.failed_count,m.quantized_count,a.document_count,a.failed_count FROM file_search_keys k,catalog_stats c,embedding_models m,fingerprint_algorithms a LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(optimization_contract);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('search_keys_ai','search_keys_au','catalog_files_ai','catalog_files_ad','catalog_files_au','catalog_source_bu','stats_waveform_ai','stats_waveform_ad','stats_waveform_au','stats_waveform_fail_ai','stats_waveform_fail_ad','stats_waveform_fail_au','stats_embedding_ai','stats_embedding_ad','stats_embedding_fail_ai','stats_embedding_fail_ad','stats_sq8_ai','stats_sq8_ad','stats_fingerprint_ai','stats_fingerprint_ad','stats_fingerprint_fail_ai','stats_fingerprint_fail_ad','stats_posting_ai','stats_posting_ad','stats_posting_au')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 25) return error.InvalidBackupSchema;
    }
    if (version >= 13) {
        const semantic_queue = prepareOn(handle, "SELECT model_id,file_id,folder_id FROM pending_embeddings INDEXED BY idx_pending_embeddings_folder LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(semantic_queue);
        const acoustic_queue = prepareOn(handle, "SELECT algorithm_id,file_id,folder_id FROM pending_fingerprints INDEXED BY idx_pending_fingerprints_folder LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(acoustic_queue);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN ('pending_embeddings_owner_ai','pending_embeddings_file_ai','pending_embeddings_file_au','pending_embeddings_result_ai','pending_embeddings_result_au','pending_embeddings_result_ad','pending_embeddings_failure_ai','pending_embeddings_failure_au','pending_embeddings_failure_ad','pending_fingerprints_owner_ai','pending_fingerprints_file_ai','pending_fingerprints_file_au','pending_fingerprints_result_ai','pending_fingerprints_result_au','pending_fingerprints_result_ad','pending_fingerprints_failure_ai','pending_fingerprints_failure_au','pending_fingerprints_failure_ad')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != 18) return error.InvalidBackupSchema;
    }
    if (version >= 19) {
        const blocks = prepareOn(handle, "SELECT b.model_id,b.block_no,b.ids,b.hashes,b.codes,d.model_id,d.block_no FROM semantic_sq8_blocks b,semantic_sq8_dirty d LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(blocks);
        const triggers = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN (" ++ semantic_blocks.triggerNames ++ ")") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(triggers);
        if (c.sqlite3_step(triggers) != c.SQLITE_ROW or c.sqlite3_column_int(triggers, 0) != semantic_blocks.triggerCount) return error.InvalidBackupSchema;
    }
    if (version >= 20) {
        // Exactly one detailed-waveform LRU index remains.
        const lru = prepareOn(handle, "SELECT (SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_waveform_tiers_detail_lru')=1 AND (SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name='idx_waveform_detailed_lru')=0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(lru);
        if (c.sqlite3_step(lru) != c.SQLITE_ROW or c.sqlite3_column_int(lru, 0) != 1) return error.InvalidBackupSchema;
    }
    if (version >= 21) {
        const sem_dec = prepareOn(handle, "SELECT model_id,folder_id,core_decoded,file_id FROM pending_embeddings INDEXED BY idx_pending_embeddings_folder_decoder LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(sem_dec);
        const ac_dec = prepareOn(handle, "SELECT algorithm_id,folder_id,core_decoded,file_id FROM pending_fingerprints INDEXED BY idx_pending_fingerprints_folder_decoder LIMIT 0") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(ac_dec);
        const dec_indexes = prepareOn(handle, "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name IN ('idx_pending_embeddings_decoder','idx_pending_embeddings_folder_decoder','idx_pending_fingerprints_decoder','idx_pending_fingerprints_folder_decoder')") catch return error.InvalidBackupSchema;
        defer _ = c.sqlite3_finalize(dec_indexes);
        if (c.sqlite3_step(dec_indexes) != c.SQLITE_ROW or c.sqlite3_column_int(dec_indexes, 0) != 4) return error.InvalidBackupSchema;
    }
}

test "every migration step chain reproduces the schema of a new catalog" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", allocator);
    defer allocator.free(root);
    const path = try std.fmt.allocPrintSentinel(allocator, "{s}/steps.sqlite", .{root}, 0);
    defer allocator.free(path);
    const Schema = struct {
        fn dump(a: std.mem.Allocator) ![]u8 {
            const stmt = try prepareLocked("SELECT type||'|'||name||'|'||coalesce(sql,'') FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' ORDER BY type,name");
            defer _ = c.sqlite3_finalize(stmt);
            var text: std.ArrayList(u8) = .empty;
            errdefer text.deinit(a);
            while (c.sqlite3_step(stmt) == c.SQLITE_ROW) {
                try text.appendSlice(a, std.mem.span(c.sqlite3_column_text(stmt, 0)));
                try text.append(a, '\n');
            }
            return text.toOwnedSlice(a);
        }
    };
    try open(allocator, path);
    defer close();
    const fresh = try Schema.dump(allocator);
    defer allocator.free(fresh);
    // Removing what versions 11...23 added, cumulatively, yields each older
    // schema; reopening must step it back to the new-catalog schema.
    const removals = [_][:0]const u8{
        shared_tags.dropForTests ++ "PRAGMA user_version=22;",
        search_page.dropForTests ++ "PRAGMA user_version=21;",
        refinement_schema.downgradeToV20ForTests ++ "PRAGMA user_version=20;",
        optimization_schema.duplicate_waveform_lru ++ "PRAGMA user_version=19;",
        semantic_blocks.dropForTests ++ "PRAGMA user_version=18;",
        selects.dropForTests ++ "PRAGMA user_version=17;",
        category_schema.dropForTests ++ "PRAGMA user_version=16;",
        metadata_schema.dropForTests ++ "PRAGMA user_version=15;",
        move_schema.dropForTests ++ "PRAGMA user_version=14;",
        storage_schema.dropForTests ++ "PRAGMA user_version=13;",
        refinement_schema.dropForTests ++ "PRAGMA user_version=12;",
        optimization_schema.dropForTests ++ "PRAGMA user_version=11;",
        DROP_QUANTIZED_INDEX_SQL ++ "PRAGMA user_version=10;",
    };
    for (removals, 0..) |_, depth| {
        for (removals[0 .. depth + 1]) |sql| try execLocked(sql);
        close();
        try open(allocator, path);
        try std.testing.expectEqual(SCHEMA_VERSION, try schemaVersion());
        const migrated = try Schema.dump(allocator);
        defer allocator.free(migrated);
        try std.testing.expectEqualStrings(fresh, migrated);
    }
}
