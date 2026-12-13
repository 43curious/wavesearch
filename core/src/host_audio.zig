//! Refinement for formats the core cannot decode (MP3, AAC, FLAC, Ogg, ...).
//! A host that enables this decodes each listed file once and streams its PCM
//! into a `Session`, which produces the same fingerprint and CLAP windows as
//! the core's WAV/AIFF readers and publishes them through the same paths.
//! Without it, core refinement records those files as failures, as before.
const std = @import("std");
const db = @import("db.zig");
const acoustic = @import("acoustic.zig");
const fingerprint = @import("fingerprint.zig");
const clap_audio = @import("clap_audio.zig");
const clap_provider = @import("clap_provider.zig");
const cancellation = @import("cancellation.zig");
const onnx = @import("onnx_runtime.zig");

/// Analysis a file still needs. Bits match `WS_HOST_AUDIO_*` in the C API.
pub const Needs = packed struct(u32) {
    fingerprint: bool = false,
    semantic: bool = false,
    _: u30 = 0,

    pub fn any(self: Needs) bool {
        return self.fingerprint or self.semantic;
    }
};

/// Failure code for host-decoded files. Enabling host decoding retries only
/// the core's own unsupported/decode failures, never these.
const FAILURE_CODE = "host_decode";

var host_decoding = std.atomic.Value(bool).init(false);

pub fn enabled() bool {
    return host_decoding.load(.acquire);
}

/// Turning host decoding on makes compressed files that core refinement
/// previously recorded as unsupported or undecodable pending again.
pub fn setEnabled(on: bool) !void {
    if (on) try db.fingerprints.clearCoreCompressedFailures();
    host_decoding.store(on, .release);
}

pub const Item = struct {
    file_id: i32,
    content_hash: i64,
    needs: Needs,
    path: []u8,

    pub fn deinit(self: *Item, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        self.* = undefined;
    }
};

/// The first compressed file after `after_id` that awaits a fingerprint or,
/// with a loaded semantic provider, an embedding.
pub fn next(allocator: std.mem.Allocator, folder_id: ?i32, after_id: i32) !?Item {
    const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
    const acoustic_files = try db.fingerprints.pendingFingerprintFilesAfter(allocator, algorithm_id, folder_id, 1, after_id, .host_decoded);
    defer db.embeddings.freePendingSemanticFiles(allocator, acoustic_files);
    const semantic_files = if (activeProviderModel()) |model_id|
        try db.embeddings.pendingSemanticFilesForModelAfter(allocator, model_id, folder_id, 1, after_id, .host_decoded)
    else
        try allocator.alloc(db.embeddings.PendingSemanticFile, 0);
    defer db.embeddings.freePendingSemanticFiles(allocator, semantic_files);
    const first = if (acoustic_files.len == 0)
        (if (semantic_files.len == 0) return null else semantic_files[0])
    else if (semantic_files.len == 0 or acoustic_files[0].id <= semantic_files[0].id) acoustic_files[0] else semantic_files[0];
    return .{
        .file_id = first.id,
        .content_hash = first.source_content_hash,
        .needs = .{
            .fingerprint = acoustic_files.len != 0 and acoustic_files[0].id == first.id,
            .semantic = semantic_files.len != 0 and semantic_files[0].id == first.id,
        },
        .path = try allocator.dupe(u8, first.path),
    };
}

fn activeProviderModel() ?i64 {
    var provider = clap_provider.acquire() orelse return null;
    defer provider.release();
    return provider.provider.model_id;
}

/// Records that the host cannot decode a file for the given needs. A file
/// that changed or vanished meanwhile stays governed by its new state.
pub fn fail(allocator: std.mem.Allocator, file_id: i32, content_hash: i64, needs: Needs, detail: []const u8) !void {
    if (needs.fingerprint) {
        const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
        try db.fingerprints.recordFingerprintFailure(algorithm_id, file_id, content_hash, FAILURE_CODE, detail);
        try acoustic.rebuildGroupsIfDrained(allocator, algorithm_id);
    }
    if (needs.semantic) {
        db.embeddings.recordEmbeddingFailure(file_id, content_hash, FAILURE_CODE, detail) catch |err| switch (err) {
            error.NoActiveSemanticModel, error.StaleContentHash, error.FileNotFound => {},
            else => return err,
        };
        if (clap_provider.acquire()) |*ref| {
            var provider_ref = ref.*;
            defer provider_ref.release();
            clap_provider.releaseAudioIfDrained(provider_ref.provider);
        }
    }
}

/// One file's decoded PCM. Pushing runs fingerprint analysis incrementally,
/// so memory stays bounded by one fingerprint chunk plus the CLAP windows.
pub const Session = struct {
    allocator: std.mem.Allocator,
    file_id: i32,
    content_hash: i64,
    needs: Needs,
    stream: clap_audio.PcmStream,
    analyzer: ?fingerprint.Analyzer,
    /// Why the declared length cannot be fingerprinted; recorded at finish,
    /// once the pushed frames confirm the length.
    fingerprint_limit: ?anyerror,
    model_id: ?i64,

    pub fn create(allocator: std.mem.Allocator, file_id: i32, content_hash: i64, requested: Needs, frames: usize, channels: u16, sample_rate: u32) !*Session {
        var needs = requested;
        const model_id = if (needs.semantic) activeProviderModel() else null;
        needs.semantic = model_id != null;
        if (!needs.any() or sample_rate == 0) return error.InvalidPcmContract;
        const limit = if (needs.fingerprint) clap_audio.PcmStream.fingerprintLimit(frames, sample_rate) else null;
        const self = try allocator.create(Session);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .file_id = file_id,
            .content_hash = content_hash,
            .needs = needs,
            .stream = try clap_audio.PcmStream.init(allocator, frames, channels, sample_rate, needs.fingerprint and limit == null, needs.semantic),
            .analyzer = if (needs.fingerprint and limit == null) fingerprint.Analyzer.init(allocator) else null,
            .fingerprint_limit = limit,
            .model_id = model_id,
        };
        return self;
    }

    pub fn destroy(self: *Session) void {
        if (self.analyzer) |*analyzer| analyzer.deinit();
        self.stream.deinit();
        const allocator = self.allocator;
        allocator.destroy(self);
    }

    /// Appends interleaved frames; see `PcmStream.push` for length handling.
    pub fn push(self: *Session, interleaved: []const f32) !void {
        try self.stream.push(interleaved);
        const analyzer = &(self.analyzer orelse return);
        var samples: [4096]f32 = undefined;
        while (true) {
            const count = try self.stream.nextFingerprint(&samples);
            if (count == 0) break;
            try analyzer.push(samples[0..count]);
        }
    }

    /// Publishes the analysis once every declared frame arrived. Returns what
    /// was published; a file that changed meanwhile stays pending.
    pub fn finish(self: *Session, expected_generation: u64) !Needs {
        const cancel = cancellation.beginExpected(expected_generation);
        defer cancellation.end();
        if (cancel.isCancelled()) return error.Cancelled;
        if (!self.stream.complete()) return error.HostAudioLengthMismatch;
        db.captureMoveIdentity(self.file_id, self.content_hash, cancel) catch |err| {
            if (err == error.Cancelled) return err;
            // As in core refinement, a move proof is optional.
        };
        var published: Needs = .{};
        if (self.needs.fingerprint) {
            const algorithm_id = try db.fingerprints.ensureFingerprintAlgorithm(fingerprint.ALGORITHM_KEY);
            if (self.analyzer) |*analyzer| {
                if (analyzer.finish()) |landmarks| {
                    defer self.allocator.free(landmarks);
                    if (cancel.isCancelled()) return error.Cancelled;
                    published.fingerprint = try acoustic.publishLandmarks(self.allocator, algorithm_id, self.file_id, self.content_hash, landmarks, null, cancel);
                } else |err| {
                    if (!acoustic.isTerminalAudioError(err)) return err;
                    try recordFingerprintFailure(algorithm_id, self.file_id, self.content_hash, err);
                }
            } else try recordFingerprintFailure(algorithm_id, self.file_id, self.content_hash, self.fingerprint_limit.?);
            try acoustic.rebuildGroupsIfDrained(self.allocator, algorithm_id);
        }
        if (self.needs.semantic) semantic: {
            var provider_ref = clap_provider.acquire() orelse break :semantic;
            defer provider_ref.release();
            const provider = provider_ref.provider;
            // A model switched mid-decode leaves the file pending for the new one.
            if (provider.model_id != self.model_id.?) break :semantic;
            defer clap_provider.releaseAudioIfDrained(provider);
            var windows = try self.stream.windowReader();
            var embedding: [onnx.EMBEDDING_DIMENSION]f32 = undefined;
            try provider.embedAudioReader(&windows, cancel, &embedding);
            if (cancel.isCancelled()) return error.Cancelled;
            db.embeddings.upsertSemanticEmbeddingForModel(self.allocator, provider.model_id, self.file_id, self.content_hash, &embedding) catch |err| switch (err) {
                error.StaleContentHash, error.FileNotFound => break :semantic,
                else => return err,
            };
            published.semantic = true;
        }
        return published;
    }
};

fn recordFingerprintFailure(algorithm_id: i64, file_id: i32, content_hash: i64, err: anyerror) !void {
    try db.fingerprints.recordFingerprintFailure(algorithm_id, file_id, content_hash, FAILURE_CODE, @errorName(err));
}
