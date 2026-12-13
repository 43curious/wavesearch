const std = @import("std");
const audio_formats = @import("audio_formats.zig");
const manifest_mod = @import("model_manifest.zig");
const tokenizer_mod = @import("tokenizer.zig");
const clap_audio = @import("clap_audio.zig");
const host_audio = @import("host_audio.zig");
const onnx = @import("onnx_runtime.zig");
const db = @import("db.zig");
const cancellation = @import("cancellation.zig");
const sync = @import("sync.zig");
const vector_mod = @import("vector.zig");
const query_cancel = @import("query.zig");
const spanish_prompts = @import("spanish_prompts.zig");

pub const CACHE_CAPACITY: usize = 32;
pub const INDEX_BATCH_SIZE: usize = 32;
pub const MAX_CACHED_QUERY_BYTES: usize = 4096;

const CacheEntry = struct {
    query: []u8,
    embedding: [onnx.EMBEDDING_DIMENSION]f32,
    last_used: u64,
};

/// Bounded LRU text-embedding cache keyed on ASCII-lowercased, whitespace-collapsed prompts.
pub const TextCache = struct {
    entries: [CACHE_CAPACITY]?CacheEntry = @splat(null),
    tick: u64 = 0,

    pub fn deinit(self: *TextCache, allocator: std.mem.Allocator) void {
        for (&self.entries) |*entry| if (entry.*) |value| {
            allocator.free(value.query);
            entry.* = null;
        };
    }

    pub fn normalizeKey(input: []const u8, buf: []u8) []const u8 {
        var len: usize = 0;
        var pending_space = false;
        for (input) |ch| {
            if (std.ascii.isWhitespace(ch)) {
                if (len > 0) pending_space = true;
                continue;
            }
            if (pending_space) {
                if (len == buf.len) return input;
                buf[len] = ' ';
                len += 1;
                pending_space = false;
            }
            if (len == buf.len) return input;
            buf[len] = std.ascii.toLower(ch);
            len += 1;
        }
        return buf[0..len];
    }

    pub fn get(self: *TextCache, key: []const u8, output: []f32) bool {
        for (&self.entries) |*slot| if (slot.*) |*value| {
            if (std.mem.eql(u8, value.query, key)) {
                self.tick +%= 1;
                value.last_used = self.tick;
                @memcpy(output, &value.embedding);
                return true;
            }
        };
        return false;
    }

    pub fn put(self: *TextCache, allocator: std.mem.Allocator, key: []const u8, vector: []const f32) !void {
        if (key.len > MAX_CACHED_QUERY_BYTES or vector.len != onnx.EMBEDDING_DIMENSION) return;
        self.tick +%= 1;
        for (&self.entries) |*slot| if (slot.*) |*value| {
            if (std.mem.eql(u8, value.query, key)) {
                value.last_used = self.tick;
                @memcpy(&value.embedding, vector);
                return;
            }
        };
        var victim: usize = 0;
        var oldest: u64 = std.math.maxInt(u64);
        for (self.entries, 0..) |entry, i| {
            if (entry == null) {
                victim = i;
                break;
            }
            if (entry.?.last_used < oldest) {
                oldest = entry.?.last_used;
                victim = i;
            }
        }
        const owned = try allocator.dupe(u8, key);
        if (self.entries[victim]) |old| allocator.free(old.query);
        var copy: [onnx.EMBEDDING_DIMENSION]f32 = undefined;
        @memcpy(&copy, vector);
        self.entries[victim] = .{ .query = owned, .embedding = copy, .last_used = self.tick };
    }
};

pub const Provider = struct {
    allocator: std.mem.Allocator,
    manifest: manifest_mod.Manifest,
    sessions: onnx.ClapSessions,
    tokenizer: tokenizer_mod.Tokenizer,
    model_id: i64,
    cache_mutex: sync.Mutex = .{},
    // Serializes cache misses (ONNX text inference is already serialized in
    // onnx_bridge.c) so concurrent identical misses share one inference.
    text_infer_mutex: sync.Mutex = .{},
    text_cache: TextCache = .{},

    fn deinit(self: *Provider) void {
        self.text_cache.deinit(self.allocator);
        self.tokenizer.deinit();
        self.sessions.deinit();
        self.manifest.deinit();
        self.allocator.destroy(self);
    }

    pub fn tokenize(self: *const Provider, query: []const u8, ids: []i64, mask: []i64) !void {
        return self.tokenizer.encode(query, ids, mask);
    }

    pub fn embedText(self: *Provider, query: []const u8, output: []f32) !void {
        try query_cancel.check();
        if (output.len != onnx.EMBEDDING_DIMENSION) return error.InvalidEmbeddingDimension;
        if (query.len > MAX_CACHED_QUERY_BYTES) return error.QueryTooLong;
        // The text encoder is English-only; Spanish queries get English prompts.
        var prompt_buffer: [1024]u8 = undefined;
        const prompt = spanish_prompts.prompt(query, &prompt_buffer);
        var key_buffer: [1024]u8 = undefined;
        const cache_key = TextCache.normalizeKey(prompt, &key_buffer);
        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();
            if (self.text_cache.get(cache_key, output)) return;
        }

        // Single-flight miss handling: re-check the cache after acquiring the
        // inference lock so concurrent callers for the same query reuse the result.
        self.text_infer_mutex.lock();
        defer self.text_infer_mutex.unlock();
        try query_cancel.check();
        {
            self.cache_mutex.lock();
            defer self.cache_mutex.unlock();
            if (self.text_cache.get(cache_key, output)) return;
        }

        var ids: [onnx.TEXT_TOKENS]i64 = undefined;
        var mask: [onnx.TEXT_TOKENS]i64 = undefined;
        try self.tokenizer.encode(prompt, &ids, &mask);
        try query_cancel.check();
        try self.sessions.runText(&ids, &mask, output);
        try query_cancel.check();

        self.cache_mutex.lock();
        defer self.cache_mutex.unlock();
        try self.text_cache.put(self.allocator, cache_key, output);
    }

    pub fn embedAudio(self: *Provider, path: []const u8, output: []f32) !void {
        return self.embedAudioWithCancellation(path, null, output);
    }

    pub fn embedAudioWithCancellation(self: *Provider, path: []const u8, cancel: ?cancellation.Token, output: []f32) !void {
        if (output.len != onnx.EMBEDDING_DIMENSION) return error.InvalidEmbeddingDimension;
        var threaded: std.Io.Threaded = .init(self.allocator, .{});
        defer threaded.deinit();
        var reader = try clap_audio.WindowReader.initFile(self.allocator, threaded.io(), path);
        defer reader.deinit();
        return self.embedAudioReader(&reader, cancel, output);
    }

    /// Canonical mean pooling shared by file indexing, host-decoded audio and
    /// the coverage baseline. `reader` yields canonical windows through
    /// `next` (a `WindowReader` or `PcmStream.RenderedWindows`); the caller
    /// keeps its input alive through inference.
    pub fn embedAudioReader(self: *Provider, reader: anytype, cancel: ?cancellation.Token, output: []f32) !void {
        if (output.len != onnx.EMBEDDING_DIMENSION) return error.InvalidEmbeddingDimension;
        const waveform = try self.allocator.alloc(f32, clap_audio.WINDOW_SAMPLES);
        defer self.allocator.free(waveform);
        var sum: [onnx.EMBEDDING_DIMENSION]f64 = @splat(0);
        var window_embedding: [onnx.EMBEDDING_DIMENSION]f32 = undefined;
        var count: usize = 0;
        while (try reader.next(waveform)) {
            if (cancel) |token| if (token.isCancelled()) return error.Cancelled;
            try query_cancel.check();
            try self.sessions.runAudio(waveform, &window_embedding);
            try query_cancel.check();
            if (cancel) |token| if (token.isCancelled()) return error.Cancelled;
            for (&sum, window_embedding) |*total, value| total.* += value;
            count += 1;
        }
        if (count == 0) return error.EmptyAudio;
        for (output, sum) |*destination, total| destination.* = @floatCast(total / @as(f64, @floatFromInt(count)));
        try vector_mod.normalize(output);
    }
};

const Lifecycle = sync.Lifecycle(Provider);
var lifecycle: Lifecycle = .{};

pub const Ref = Lifecycle.Ref;

pub fn acquire() ?Ref {
    return lifecycle.acquire();
}

pub fn isLoaded() bool {
    return lifecycle.isLoaded();
}

/// Verifies all manifest artifacts before parsing the tokenizer or loading any
/// ONNX graph. A successful load registers and activates exactly that pack.
/// Counters make this independent of catalog size; do not infer into an empty
/// or differently configured model catalog.
pub fn canSearch() bool {
    var reference = acquire() orelse return false;
    defer reference.release();
    return db.embeddings.hasActiveEmbeddingsForModel(reference.provider.manifest.key());
}

pub fn load(runtime_library_path: []const u8, model_dir: []const u8, intra_op_threads: u31) !void {
    if (runtime_library_path.len == 0 or model_dir.len == 0 or intra_op_threads == 0) return error.InvalidProviderArguments;
    try lifecycle.beginLoad();
    errdefer lifecycle.abortLoad();

    // Hashing the model pack and constructing the text session (the audio
    // session opens on first audio inference) is intentionally outside the
    // publication lock. Searches remain lexical instead of blocking for the
    // duration of provider startup.
    const allocator = std.heap.c_allocator;
    var threaded: std.Io.Threaded = .init(allocator, .{});
    defer threaded.deinit();
    var manifest = try manifest_mod.loadAndVerify(allocator, threaded.io(), model_dir);
    errdefer manifest.deinit();
    const tokenizer_path = try manifest.artifactPath(allocator, 2);
    defer allocator.free(tokenizer_path);
    var tokenizer_instance = try tokenizer_mod.Tokenizer.initFromFile(allocator, threaded.io(), tokenizer_path);
    errdefer tokenizer_instance.deinit();
    const audio_path = try manifest.artifactPath(allocator, 0);
    defer allocator.free(audio_path);
    const text_path = try manifest.artifactPath(allocator, 1);
    defer allocator.free(text_path);
    var sessions = try onnx.ClapSessions.init(runtime_library_path, audio_path, text_path, intra_op_threads);
    errdefer sessions.deinit();
    const provider = try allocator.create(Provider);
    errdefer allocator.destroy(provider);
    const model_id = try db.embeddings.setSemanticModel(manifest.key(), onnx.EMBEDDING_DIMENSION);
    provider.* = .{
        .allocator = allocator,
        .manifest = manifest,
        .sessions = sessions,
        .tokenizer = tokenizer_instance,
        .model_id = model_id,
    };

    lifecycle.publish(provider);
}

/// Detaches the provider first so no new references can be acquired, then
/// waits for active text/audio/indexing calls before freeing sessions.
pub fn unload() void {
    if (lifecycle.detachForUnload()) |provider| {
        lifecycle.awaitDrain();
        provider.deinit();
        lifecycle.finishUnload();
    }
}

pub fn embedText(query: []const u8, output: []f32) !void {
    var provider_ref = acquire() orelse return error.ProviderNotLoaded;
    defer provider_ref.release();
    return provider_ref.provider.embedText(query, output);
}

pub fn embedAudio(path: []const u8, output: []f32) !void {
    var provider_ref = acquire() orelse return error.ProviderNotLoaded;
    defer provider_ref.release();
    return provider_ref.provider.embedAudio(path, output);
}

pub const IndexResult = struct {
    successful: usize = 0,
    attempted: usize = 0,
    failed: usize = 0,
};

pub fn indexPending(allocator: std.mem.Allocator, folder_id: ?i32, max_files: usize) !IndexResult {
    return indexPendingExpected(allocator, folder_id, max_files, cancellation.currentGeneration());
}

/// Releases the lazy audio encoder once no embedding remains pending for this
/// model in any folder or format (core or host-decoded). Preserves the text
/// session and prompt cache, and synchronizes with in-flight `runAudio` via
/// `ClapSessions.audio_mutex`.
pub fn releaseAudioIfDrained(provider: *Provider) void {
    if (!provider.sessions.audioLoaded()) return;
    if (!(db.embeddings.hasPendingEmbeddings(provider.model_id) catch true)) {
        provider.sessions.releaseAudio();
    }
}

pub fn indexPendingExpected(allocator: std.mem.Allocator, folder_id: ?i32, max_files: usize, expected_generation: u64) !IndexResult {
    const cancel = cancellation.beginExpected(expected_generation);
    defer cancellation.end();
    if (cancel.isCancelled()) return error.Cancelled;
    var provider_ref = acquire() orelse return error.ProviderNotLoaded;
    defer provider_ref.release();
    const provider = provider_ref.provider;
    var result = IndexResult{};
    var cursor: i32 = 0;
    // Release the lazy audio encoder whenever this bounded or unbounded step
    // (success, terminal failure, or empty fetch) leaves zero pending work
    // globally for this model.
    defer releaseAudioIfDrained(provider);

    while (max_files == 0 or result.attempted < max_files) {
        if (cancel.isCancelled()) return error.Cancelled;
        const remaining = if (max_files == 0) INDEX_BATCH_SIZE else @min(INDEX_BATCH_SIZE, max_files - result.attempted);
        if (remaining == 0) break;
        // With host decoding, compressed files wait for the host instead of
        // being recorded as unsupported.
        const formats: db.embeddings.PendingFormats = if (host_audio.enabled()) .built_in else .all;
        const pending = try db.embeddings.pendingSemanticFilesForModelAfter(allocator, provider.model_id, folder_id, remaining, cursor, formats);
        defer db.embeddings.freePendingSemanticFiles(allocator, pending);
        if (pending.len == 0) break;
        cursor = pending[pending.len - 1].id;

        for (pending) |file| {
            if (cancel.isCancelled()) return error.Cancelled;
            result.attempted += 1;
            if (!audio_formats.isCoreDecodedPath(file.path)) {
                try db.embeddings.recordEmbeddingFailureForModel(provider.model_id, file.id, file.source_content_hash, "unsupported", "built-in semantic indexing supports WAV and uncompressed AIFF/AIFC");
                result.failed += 1;
                continue;
            }
            db.captureMoveIdentity(file.id, file.source_content_hash, cancel) catch |err| {
                if (err == error.Cancelled) return err;
            };
            var embedding: [onnx.EMBEDDING_DIMENSION]f32 = undefined;
            provider.embedAudioWithCancellation(file.path, cancel, &embedding) catch |err| {
                // Only deterministic file/codec defects are terminal. Runtime,
                // memory, I/O, and model failures remain pending and abort this
                // pass so a later call can retry them.
                if (!isTerminalDecodeError(err)) return err;
                try db.embeddings.recordEmbeddingFailureForModel(provider.model_id, file.id, file.source_content_hash, "decode", @errorName(err));
                result.failed += 1;
                continue;
            };
            if (cancel.isCancelled()) return error.Cancelled;
            db.embeddings.upsertSemanticEmbeddingForModel(allocator, provider.model_id, file.id, file.source_content_hash, &embedding) catch |err| {
                // A stale row is an indexing race, not a permanent audio
                // failure. Leave it pending under its new content hash.
                if (err == error.StaleContentHash or err == error.FileNotFound) continue;
                return err;
            };
            result.successful += 1;
        }
    }
    return result;
}

fn isTerminalDecodeError(err: anyerror) bool {
    return switch (err) {
        error.FileTooLarge,
        error.TruncatedWav,
        error.NotWav,
        error.MalformedRiff,
        error.MalformedChunk,
        error.ChunkTooLarge,
        error.TruncatedChunk,
        error.DuplicateFormatChunk,
        error.MultipleDataChunks,
        error.MissingFormatChunk,
        error.MissingDataChunk,
        error.EmptyAudio,
        error.PartialAudioFrame,
        error.AudioTooLarge,
        error.MalformedFormat,
        error.UnsupportedChannelCount,
        error.UnsupportedSampleRate,
        error.MalformedExtensibleFormat,
        error.UnsupportedEncoding,
        error.UnsupportedBitDepth,
        error.UnsupportedValidBits,
        error.NonFiniteSample,
        error.InvalidFrameRange,
        error.ResamplerFailure,
        error.TruncatedAudio,
        error.TruncatedAiff,
        error.MalformedAiff,
        => true,
        else => false,
    };
}

test "TextCache normalizes case/whitespace and evicts least-recently-used entries" {
    const allocator = std.testing.allocator;
    var cache = TextCache{};
    defer cache.deinit(allocator);

    var key_buf: [64]u8 = undefined;
    try std.testing.expectEqualStrings("rain loop", TextCache.normalizeKey("  Rain   LOOP\t", &key_buf));

    var vec: [onnx.EMBEDDING_DIMENSION]f32 = @splat(0);
    var out: [onnx.EMBEDDING_DIMENSION]f32 = @splat(0);
    var name_buf: [32]u8 = undefined;
    for (0..CACHE_CAPACITY) |i| {
        vec[0] = @floatFromInt(i);
        const key = std.fmt.bufPrint(&name_buf, "query {d}", .{i}) catch unreachable;
        try cache.put(allocator, key, &vec);
    }
    // Touch "query 0" so "query 1" becomes the LRU victim.
    try std.testing.expect(cache.get("query 0", &out));
    try std.testing.expectEqual(@as(f32, 0), out[0]);

    vec[0] = 999;
    try cache.put(allocator, "query new", &vec);
    try std.testing.expect(cache.get("query 0", &out));
    try std.testing.expect(!cache.get("query 1", &out));
    try std.testing.expect(cache.get("query new", &out));
    try std.testing.expectEqual(@as(f32, 999), out[0]);
}
