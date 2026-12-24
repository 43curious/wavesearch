//! Edits an indexed WAV's descriptive metadata and optionally gives it its
//! Universal Category System name. The catalog row follows the file: its ID,
//! tags and acoustic analysis stay, because the audio is untouched.
const std = @import("std");
const audio_formats = @import("audio_formats.zig");
const db = @import("db.zig");
const file_identity = @import("file_identity.zig");
const index_stage = @import("index_stage.zig");
const scan_inspect = @import("scan_inspect.zig");
const wav_edit = @import("wav_edit.zig");
const c = db.c;

pub const Options = struct { ucs_name: bool = false };

const Indexed = struct { path: []const u8, relative_path: []const u8, identity: file_identity.Recorded };

fn indexed(arena: std.mem.Allocator, file_id: i32) !Indexed {
    db.lock();
    defer db.mutex.unlock();
    const stmt = try db.prepareLocked("SELECT path,relative_path,content_hash,file_size,mtime_ns,identity_kind,hash_algorithm FROM files WHERE id=?");
    defer _ = c.sqlite3_finalize(stmt);
    try db.bindInt(stmt, 1, file_id);
    const rc = c.sqlite3_step(stmt);
    if (rc == c.SQLITE_DONE) return error.FileNotFound;
    if (rc != c.SQLITE_ROW) return error.StepFailed;
    return .{
        .path = try arena.dupe(u8, db.columnSlice(stmt, 0)),
        .relative_path = try arena.dupe(u8, db.columnSlice(stmt, 1)),
        .identity = try db.columnIdentity(stmt, 2),
    };
}

/// The caller serializes this with scans.
pub fn edit(gpa: std.mem.Allocator, io: std.Io, file_id: i32, fields: wav_edit.Fields, options: Options) !void {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try indexed(arena, file_id);
    const format = audio_formats.forPath(source.path) orelse return error.MetadataNotEditable;
    if (format.metadata != .wav_chunks) return error.MetadataNotEditable;
    {
        // Analysis carries over only when it described the bytes found here.
        var file = try file_identity.Source.init(io, source.path, source.identity);
        defer file.deinit();
        try file.validateHash();
    }

    // Resolve the new name first, so a sound that cannot have one stays unchanged.
    var path = source.path;
    var relative_path = source.relative_path;
    if (options.ucs_name) {
        var named = try wav_edit.read(arena, io, source.path);
        inline for (@typeInfo(wav_edit.Fields).@"struct".field_names) |field| {
            if (@field(fields, field)) |value| @field(named, field) = value;
        }
        const stem = try wav_edit.ucsName(arena, source.path, named) orelse return error.IncompleteUCSName;
        const name = try std.mem.concat(arena, u8, &.{ stem, std.fs.path.extension(source.path) });
        path = try std.fs.path.join(arena, &.{ std.fs.path.dirname(source.path) orelse return error.FileNotFound, name });
        const folder = if (std.mem.lastIndexOfScalar(u8, source.relative_path, '/')) |slash| source.relative_path[0 .. slash + 1] else "";
        relative_path = try std.mem.concat(arena, u8, &.{ folder, name });
    }
    const renames = !std.mem.eql(u8, path, source.path);
    if (renames and !try available(io, source.path, path)) return error.PathAlreadyExists;

    try wav_edit.write(gpa, io, source.path, fields);
    if (renames) try rename(io, source.path, path);
    errdefer if (renames) rename(io, path, source.path) catch {};

    var buffers: scan_inspect.Buffers = .{};
    defer buffers.deinit(gpa);
    const row = try scan_inspect.inspect(gpa, io, .{
        .full_path = path,
        .relative_path = relative_path,
        .format = format,
        .pre_stat = null,
        .move_proof = false,
    }, .{
        .deep = source.identity.kind == .full,
        .fast = source.identity.kind == .fast_provisional,
    }, &buffers);
    try index_stage.publishEdit(file_id, source.identity.hash, row);
}

/// Free, or the same file under another capitalization.
fn available(io: std.Io, old: []const u8, new: []const u8) !bool {
    const cwd = std.Io.Dir.cwd();
    const taken = cwd.statFile(io, new, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return true,
        else => return err,
    };
    return std.ascii.eqlIgnoreCase(old, new) and taken.inode == (try cwd.statFile(io, old, .{ .follow_symlinks = false })).inode;
}

fn rename(io: std.Io, old: []const u8, new: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    cwd.renamePreserve(old, cwd, new, io) catch |err| switch (err) {
        // Some volumes cannot refuse to replace, and a change of capitalization
        // finds the file itself in the way.
        error.OperationUnsupported, error.PathAlreadyExists => {
            if (!try available(io, old, new)) return error.PathAlreadyExists;
            try cwd.rename(old, cwd, new, io);
        },
        else => return err,
    };
}
