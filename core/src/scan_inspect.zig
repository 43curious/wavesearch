//! Per-file scan inspection: open, technical/descriptive metadata and identity
//! hashing. The walk thread owns the index stage; `Pool` runs inspections on a
//! few worker threads and hands finished rows back for staging. Publication
//! orders rows by relative path, so completion order cannot change file IDs.
const std = @import("std");
const audio_formats = @import("audio_formats.zig");
const audio_file = @import("audio_file.zig");
const clap_audio = @import("clap_audio.zig");
const compressed_metadata = @import("compressed_metadata.zig");
const db = @import("db.zig");
const file_identity = @import("file_identity.zig");
const scan_issues = @import("scan_issues.zig");
const search = @import("search.zig");
const sync = @import("sync.zig");
const ucs = @import("ucs.zig");
const wav_chunks = @import("wav_chunks.zig");
const wav_metadata = @import("wav_metadata.zig");

/// A file the walk could not retain unchanged. Paths are borrowed for
/// `inspect`; `Pool.submit` copies them.
pub const Job = struct {
    full_path: []const u8,
    relative_path: []const u8,
    format: audio_formats.Format,
    /// The walk's stat, or null for a deep scan, which retains nothing.
    pre_stat: ?std.Io.File.Stat,
    /// The stage holds a moved-file candidate of this size, so a sampled
    /// identity also needs a complete-byte digest. Decided by the walk thread.
    move_proof: bool,
};

pub const Buffers = struct {
    text: std.ArrayList(u8) = .empty,
    description: std.ArrayList(u8) = .empty,
    prefix: std.ArrayList(u8) = .empty,

    pub fn deinit(self: *Buffers, allocator: std.mem.Allocator) void {
        inline for (.{ &self.text, &self.description, &self.prefix }) |list| list.deinit(allocator);
    }
};

/// Returns the staged row. Its strings borrow `job` and `buffers`.
pub fn inspect(allocator: std.mem.Allocator, io: std.Io, job: Job, options: search.IndexOptions, buffers: *Buffers) !db.ScannedFile {
    const text = &buffers.text;
    const description = &buffers.description;
    const prefix = &buffers.prefix;
    const format = job.format;
    const name = job.relative_path[if (std.mem.lastIndexOfScalar(u8, job.relative_path, '/')) |slash| slash + 1 else 0..];
    var file = try std.Io.Dir.openFileAbsolute(io, job.full_path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    const file_size: i64 = @intCast(@min(stat.size, @as(u64, std.math.maxInt(i64))));
    const mtime_ns: i64 = @intCast(stat.mtime.nanoseconds);
    if (job.pre_stat == null) {
        if (options.discovered) |counter| _ = counter.fetchAdd(1, .monotonic);
    } else if (stat.inode != job.pre_stat.?.inode or stat.size != job.pre_stat.?.size or stat.mtime.nanoseconds != job.pre_stat.?.mtime.nanoseconds) {
        return error.FileChangedDuringScan;
    }

    text.clearRetainingCapacity();
    try search.appendNormalizedPathText(allocator, text, job.relative_path);
    const prefix_limit: u64 = file_identity.FAST_HASH_BLOCK_SIZE;
    try prefix.resize(allocator, @intCast(@min(stat.size, prefix_limit)));
    if (try file.readPositionalAll(io, prefix.items, 0) != prefix.items.len) return error.FileChangedDuringScan;
    if (audio_file.bytes_read) |counter| counter.* += prefix.items.len;
    const reader = audio_file.Reader{ .handle = &file, .io = io, .size = stat.size, .prefix = prefix.items, .cancel = options.cancel };
    description.clearRetainingCapacity();
    var metadata = wav_metadata.Technical{};
    var embedded_ucs: ?u32 = null;
    const compressed_format: compressed_metadata.Format = if (format.metadata == .mp3) .mp3 else .sniff;
    var wav_chunks_found: wav_chunks.AudioChunks = .{};
    if (format.metadata == .wav_chunks) {
        metadata.limited = wav_metadata.readWithCategory(allocator, text, description, &embedded_ucs, &wav_chunks_found, reader, if (options.fast) wav_metadata.FAST_BUDGET else wav_metadata.NORMAL_BUDGET, options.cancel) catch |err| switch (err) {
            error.TruncatedMetadata, error.MalformedMetadata => true,
            else => return err,
        };
    } else {
        metadata.limited = compressed_metadata.readWithCategory(allocator, text, description, &embedded_ucs, reader, compressed_format, if (options.fast) wav_metadata.FAST_BUDGET else wav_metadata.NORMAL_BUDGET) catch |err| switch (err) {
            error.TruncatedMetadata, error.MalformedMetadata => true,
            else => return err,
        };
    }
    const resolved_ucs = ucs.fromFilename(name) orelse embedded_ucs;
    if (resolved_ucs) |index| {
        const category = ucs.entries[index];
        try wav_metadata.clean(allocator, text, category.category);
        try wav_metadata.clean(allocator, text, category.subcategory);
        try wav_metadata.clean(allocator, description, category.category);
        try wav_metadata.clean(allocator, description, category.subcategory);
    }
    var duration_ms: i32 = 0;
    if (format.core_decoded) {
        const header = if (clap_audio.headerInfoFromChunks(reader, wav_chunks_found) catch null) |found| found else clap_audio.headerInfo(reader);
        if (header) |info| {
            duration_ms = info.duration_ms;
            metadata.channels = info.channels;
            metadata.sample_rate = info.sample_rate;
            metadata.bit_depth = info.bit_depth;
            metadata.encoding = info.encoding;
        } else |err| {
            if (err == error.Cancelled) return err;
            if (err == error.MetadataReadLimit) metadata.limited = true;
        }
    } else if (compressed_metadata.headerInfo(reader, compressed_format) catch |err| switch (err) {
        error.Cancelled => return err,
        else => null,
    }) |info| {
        duration_ms = info.duration_ms;
        metadata.channels = info.channels;
        metadata.sample_rate = info.sample_rate;
        metadata.bit_depth = info.bit_depth;
        metadata.encoding = info.encoding;
    }
    var identity = try file_identity.compute(reader, if (options.deep) .deep else if (options.fast) .fast else .normal, file_size, mtime_ns, options.cancel);
    if (identity.sha256 == null and job.move_proof) {
        const complete = try file_identity.compute(reader, .deep, file_size, mtime_ns, options.cancel);
        identity.sha256 = complete.sha256;
    }
    // Reusing a descriptor must not hide a file replaced at its path
    // while we inspected it, even if its size and mtime were preserved.
    const current = std.Io.Dir.cwd().statFile(io, job.full_path, .{}) catch return error.FileChangedDuringScan;
    if (current.inode != stat.inode or current.size != stat.size or
        current.mtime.nanoseconds != stat.mtime.nanoseconds or
        current.ctime.nanoseconds != stat.ctime.nanoseconds) return error.FileChangedDuringScan;

    return .{
        .path = job.full_path,
        .relative_path = job.relative_path,
        .name = name,
        .search_text = text.items,
        .description = description.items,
        .metadata = metadata,
        .ucs_id = resolved_ucs,
        .duration_ms = duration_ms,
        .content_hash = identity.value,
        .identity_kind = identity.kind,
        .hash_algorithm = identity.algorithm,
        .sha256 = identity.sha256,
        .file_size = file_size,
        .mtime_ns = mtime_ns,
    };
}

/// Bounded inspection workers. Only the thread that calls `submit` and
/// `finish` touches the stage. At most `capacity` rows are queued, being
/// inspected or awaiting staging, so memory stays bounded on large libraries.
pub const Pool = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    options: search.IndexOptions,
    threads: []std.Thread,
    capacity: usize,
    mutex: sync.Mutex = .{},
    work_ready: sync.Condition = .{},
    progress: sync.Condition = .{},
    jobs: std.ArrayList(Owned) = .empty,
    results: std.ArrayList(Owned) = .empty,
    in_flight: usize = 0,
    closing: bool = false,
    failure: ?anyerror = null,

    /// A job's copied paths, then its inspected row's copied text.
    const Owned = struct {
        job: Job,
        row: ?db.ScannedFile = null,
        /// Set instead of `row` when only this file could not be read.
        skipped: ?scan_issues.Reason = null,

        fn free(self: Owned, allocator: std.mem.Allocator) void {
            allocator.free(self.job.full_path);
            allocator.free(self.job.relative_path);
            if (self.row) |row| {
                allocator.free(row.search_text);
                allocator.free(row.description);
            }
        }
    };

    /// `pool` must stay at this address until `deinit`.
    pub fn start(pool: *Pool, allocator: std.mem.Allocator, io: std.Io, options: search.IndexOptions, workers: usize) !void {
        pool.* = .{ .allocator = allocator, .io = io, .options = options, .threads = &.{}, .capacity = workers * 4 };
        // Pre-allocate the job ring up front so `submit` never reallocates
        // `pool.jobs` while worker threads are dequeuing under `pool.mutex`.
        try pool.jobs.ensureTotalCapacity(allocator, pool.capacity);
        errdefer pool.jobs.deinit(allocator);
        const threads = try allocator.alloc(std.Thread, workers);
        errdefer allocator.free(threads);
        var started: usize = 0;
        errdefer pool.stop(threads[0..started]);
        while (started < workers) : (started += 1) threads[started] = try std.Thread.spawn(.{}, run, .{pool});
        pool.threads = threads;
    }

    /// Stops and joins the workers and frees unstaged rows. A worker finishes
    /// the file it is inspecting first; that file's own checks still honour
    /// the scan's cancellation token.
    pub fn deinit(pool: *Pool) void {
        pool.stop(pool.threads);
        pool.allocator.free(pool.threads);
        for (pool.jobs.items) |owned| owned.free(pool.allocator);
        for (pool.results.items) |owned| owned.free(pool.allocator);
        pool.jobs.deinit(pool.allocator);
        pool.results.deinit(pool.allocator);
    }

    fn stop(pool: *Pool, threads: []std.Thread) void {
        pool.mutex.lock();
        pool.closing = true;
        pool.work_ready.broadcast();
        pool.mutex.unlock();
        for (threads) |thread| thread.join();
    }

    /// Queues `job`, staging finished rows while the queue is full.
    pub fn submit(pool: *Pool, stage: *db.IndexStage, job: Job) !void {
        const full_path = try pool.allocator.dupe(u8, job.full_path);
        errdefer pool.allocator.free(full_path);
        const relative_path = try pool.allocator.dupe(u8, job.relative_path);
        errdefer pool.allocator.free(relative_path);
        var owned_job = job;
        owned_job.full_path = full_path;
        owned_job.relative_path = relative_path;
        while (true) {
            try pool.drain(stage);
            pool.mutex.lock();
            defer pool.mutex.unlock();
            if (pool.failure) |err| return err;
            if (pool.in_flight < pool.capacity) {
                pool.jobs.appendAssumeCapacity(.{ .job = owned_job });
                pool.in_flight += 1;
                pool.work_ready.signal();
                return;
            }
            if (pool.results.items.len == 0) pool.progress.wait(&pool.mutex);
        }
    }

    /// Stages every remaining row, or returns the first worker error.
    pub fn finish(pool: *Pool, stage: *db.IndexStage) !void {
        while (true) {
            try pool.drain(stage);
            pool.mutex.lock();
            defer pool.mutex.unlock();
            if (pool.failure) |err| return err;
            if (pool.in_flight == 0) return;
            if (pool.results.items.len == 0) pool.progress.wait(&pool.mutex);
        }
    }

    fn drain(pool: *Pool, stage: *db.IndexStage) !void {
        pool.mutex.lock();
        var ready = pool.results;
        pool.results = .empty;
        pool.mutex.unlock();
        defer ready.deinit(pool.allocator);
        var staged: usize = 0;
        defer {
            for (ready.items[staged..]) |owned| owned.free(pool.allocator);
            pool.mutex.lock();
            pool.in_flight -= ready.items.len;
            pool.mutex.unlock();
        }
        while (staged < ready.items.len) {
            const owned = ready.items[staged];
            staged += 1;
            defer owned.free(pool.allocator);
            if (owned.skipped) |reason| {
                try search.skipFile(stage, pool.options, owned.job.relative_path, reason);
            } else try stage.append(owned.row.?);
        }
    }

    fn run(pool: *Pool) void {
        var buffers: Buffers = .{};
        defer buffers.deinit(pool.allocator);
        while (true) {
            pool.mutex.lock();
            while (pool.jobs.items.len == 0 and !pool.closing and pool.failure == null) pool.work_ready.wait(&pool.mutex);
            if (pool.closing or pool.failure != null) {
                pool.mutex.unlock();
                return;
            }
            var owned = pool.jobs.orderedRemove(0);
            pool.mutex.unlock();
            pool.inspectOwned(&owned, &buffers) catch |err| if (scan_issues.reasonFor(err)) |reason| {
                owned.skipped = reason;
            } else {
                owned.free(pool.allocator);
                pool.mutex.lock();
                if (pool.failure == null) pool.failure = err;
                pool.in_flight -= 1;
                pool.progress.broadcast();
                pool.work_ready.broadcast();
                pool.mutex.unlock();
                return;
            };
            pool.mutex.lock();
            defer pool.mutex.unlock();
            pool.results.append(pool.allocator, owned) catch |err| {
                owned.free(pool.allocator);
                if (pool.failure == null) pool.failure = err;
                pool.in_flight -= 1;
            };
            pool.progress.signal();
        }
    }

    fn inspectOwned(pool: *Pool, owned: *Owned, buffers: *Buffers) !void {
        var row = try inspect(pool.allocator, pool.io, owned.job, pool.options, buffers);
        const search_text = try pool.allocator.dupe(u8, row.search_text);
        errdefer pool.allocator.free(search_text);
        row.search_text = search_text;
        row.description = try pool.allocator.dupe(u8, row.description);
        owned.row = row;
    }
};
