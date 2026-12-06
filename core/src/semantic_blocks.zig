//! Schema 19: SQ8 codes packed into blocks of `BLOCK_FILES` consecutive file
//! IDs, so unfiltered semantic scans read a few large rows instead of one
//! joined row per embedding. Blocks are derived from `semantic_sq8` and
//! `files`; any change to either marks the block dirty. Readers scan dirty
//! ID ranges through `semantic_sq8` instead, so a stale block is never used.
const std = @import("std");

/// File IDs per block (`block_no = file_id / BLOCK_FILES`).
pub const BLOCK_FILES: i64 = 1024;
const per = std.fmt.comptimePrint("/{d}", .{BLOCK_FILES});

/// Marks the block of `file_id` dirty for `model_id` (a column of `m`, an
/// existing embedding model). An existence test rather than OR IGNORE: SQLite
/// applies the outer statement's conflict policy, such as an upsert's ABORT,
/// to trigger statements.
fn mark(comptime model_id: []const u8, comptime file_id: []const u8) []const u8 {
    return "INSERT INTO semantic_sq8_dirty(model_id,block_no) SELECT m.id," ++ file_id ++ per ++
        " FROM embedding_models m WHERE m.id=" ++ model_id ++
        " AND NOT EXISTS(SELECT 1 FROM semantic_sq8_dirty d WHERE d.model_id=m.id AND d.block_no=" ++ file_id ++ per ++ ");";
}

pub const create =
    "CREATE TABLE IF NOT EXISTS semantic_sq8_blocks(" ++
    "model_id INTEGER NOT NULL REFERENCES embedding_models(id) ON DELETE CASCADE," ++
    "block_no INTEGER NOT NULL," ++
    // Parallel little-endian arrays: i32 file IDs, i64 content hashes, SQ8 codes.
    "ids BLOB NOT NULL,hashes BLOB NOT NULL,codes BLOB NOT NULL," ++
    "PRIMARY KEY(model_id,block_no));" ++
    "CREATE TABLE IF NOT EXISTS semantic_sq8_dirty(" ++
    "model_id INTEGER NOT NULL REFERENCES embedding_models(id) ON DELETE CASCADE," ++
    "block_no INTEGER NOT NULL," ++
    "PRIMARY KEY(model_id,block_no)) WITHOUT ROWID;" ++
    "CREATE TRIGGER IF NOT EXISTS semantic_blocks_sq8_ai AFTER INSERT ON semantic_sq8 BEGIN " ++
    mark("new.model_id", "new.file_id") ++ " END;" ++
    "CREATE TRIGGER IF NOT EXISTS semantic_blocks_sq8_au AFTER UPDATE ON semantic_sq8 BEGIN " ++
    mark("old.model_id", "old.file_id") ++ mark("new.model_id", "new.file_id") ++ " END;" ++
    // A model deletion cascades here after its row is gone; its blocks cascade too.
    "CREATE TRIGGER IF NOT EXISTS semantic_blocks_sq8_ad AFTER DELETE ON semantic_sq8 BEGIN " ++
    mark("old.model_id", "old.file_id") ++ " END;" ++
    // Blocks include only rows whose source hash matches the file, so a hash
    // change can make an excluded row valid again without touching semantic_sq8.
    "CREATE TRIGGER IF NOT EXISTS semantic_blocks_files_au AFTER UPDATE OF id,content_hash ON files " ++
    "WHEN old.id!=new.id OR old.content_hash!=new.content_hash BEGIN " ++
    mark("m.id", "old.id") ++ mark("m.id", "new.id") ++ " END;" ++
    "CREATE TRIGGER IF NOT EXISTS semantic_blocks_files_ad AFTER DELETE ON files BEGIN " ++
    mark("m.id", "old.id") ++ " END;" ++
    // Existing codes start dirty; packing happens outside the migration.
    "INSERT OR IGNORE INTO semantic_sq8_dirty SELECT DISTINCT model_id,file_id" ++ per ++ " FROM semantic_sq8;";

/// Restored blocks are untrusted backup input: discard and mark all dirty.
pub const rebuild =
    "DELETE FROM semantic_sq8_blocks;" ++
    "INSERT OR IGNORE INTO semantic_sq8_dirty SELECT DISTINCT model_id,file_id" ++ per ++ " FROM semantic_sq8;";

pub const triggerNames = "'semantic_blocks_sq8_ai','semantic_blocks_sq8_au','semantic_blocks_sq8_ad','semantic_blocks_files_au','semantic_blocks_files_ad'";
pub const triggerCount = 5;

pub const dropForTests =
    "DROP TRIGGER IF EXISTS semantic_blocks_sq8_ai; DROP TRIGGER IF EXISTS semantic_blocks_sq8_au;" ++
    "DROP TRIGGER IF EXISTS semantic_blocks_sq8_ad; DROP TRIGGER IF EXISTS semantic_blocks_files_au;" ++
    "DROP TRIGGER IF EXISTS semantic_blocks_files_ad;" ++
    "DROP TABLE IF EXISTS semantic_sq8_dirty; DROP TABLE IF EXISTS semantic_sq8_blocks;";
