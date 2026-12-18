const std = @import("std");
const db = @import("db.zig");
const search = @import("search.zig");
const audio = @import("audio.zig");
const types = @import("types.zig");
const semantic = @import("semantic.zig");
const vector = @import("vector.zig");
const clap_provider = @import("clap_provider.zig");
const acoustic = @import("acoustic.zig");
const host_audio = @import("host_audio.zig");
const fingerprint = @import("fingerprint.zig");
const clap_audio = @import("clap_audio.zig");
const audio_formats = @import("audio_formats.zig");
const operations = @import("operations.zig");
const waveform = @import("waveform.zig");
const spectrum = @import("spectrum.zig");
const cancellation = @import("cancellation.zig");
const sync = @import("sync.zig");
const query_cancel = @import("query.zig");
const refinement_schedule = @import("refinement_schedule.zig");
/// Superseded and legacy exports; see that file before adding to it.
pub const superseded = @import("main_c_superseded.zig");
comptime {
    _ = superseded;
}

pub const WSResult = types.WSResult;
pub const WSSelectsImportReport = types.WSSelectsImportReport;
const selects = @import("selects.zig");
pub const WSCategory = types.WSCategory;
pub const WSFileMetadata = types.WSFileMetadata;
pub const WSFileIdentity = types.WSFileIdentity;
pub const WSDuplicateVerification = types.WSDuplicateVerification;
pub const WSFingerprintStorageResult = types.WSFingerprintStorageResult;
pub const WSSemanticStatus = types.WSSemanticStatus;
pub const WSAcousticStatus = types.WSAcousticStatus;
pub const WSExampleResult = types.WSExampleResult;
pub const WSAcousticGroup = types.WSAcousticGroup;
pub const WSOperationStatus = types.WSOperationStatus;
pub const WSIntegrityReport = types.WSIntegrityReport;
pub const WSWaveformWorkItem = types.WSWaveformWorkItem;
pub const WSWaveformWorkClaim = types.WSWaveformWorkClaim;
pub const WSHostAudioItem = types.WSHostAudioItem;
pub const WSWaveformCacheStatus = types.WSWaveformCacheStatus;
pub const WSWaveformAnalyzerConfig = types.WSWaveformAnalyzerConfig;
pub const WSWaveformPCMBuffer = types.WSWaveformPCMBuffer;
pub const WSWaveformResultInfo = types.WSWaveformResultInfo;
pub const WSWaveformPeak = types.WSWaveformPeak;
const allocator = std.heap.c_allocator;
// Indexing and waveform generation can both update waveform state. Serialize
// those mutations, while searches remain available during the filesystem scan.
var mutation_mutex: sync.Mutex = .{};
threadlocal var last_error_buf: [256:0]u8 = @splat(0);

pub export fn ws_abi_version() u32 {
    return 1;
}

pub export fn ws_capabilities() u64 {
    // Compiled API families, independent of mutable catalog/provider state.
    const c = @import("c");
    return c.WS_CAP_QUERY_CANCELLATION | c.WS_CAP_WAVEFORM_V1 |
        c.WS_CAP_EXTERNAL_SEMANTIC | c.WS_CAP_CLAP |
        c.WS_CAP_EXACT_DUPLICATES | c.WS_CAP_FINGERPRINT_REPACK | c.WS_CAP_FILE_LOOKUP | c.WS_CAP_FILE_METADATA | c.WS_CAP_UCS_CATEGORIES | c.WS_CAP_PORTABLE_SELECTS | c.WS_CAP_SPECTRUM | c.WS_CAP_SELECTS_REMOVE | c.WS_CAP_SELECTS_RENAME | c.WS_CAP_HOST_AUDIO | c.WS_CAP_SUBTREE_SCAN | c.WS_CAP_REFINEMENT_POLICY | c.WS_CAP_CORE_FORMATS | c.WS_CAP_PARALLEL_SCAN | c.WS_CAP_LONG_PATHS | c.WS_CAP_ENGINE_HANDLE;
}

pub export fn ws_core_decodes_path(path: ?[*:0]const u8) c_int {
    return @intFromBool(audio_formats.isCoreDecodedPath(std.mem.span(path orelse return 0)));
}

fn lockMutations() void {
    mutation_mutex.lock();
}
pub fn setLastError(err: anyerror) void {
    setLastErrorMessage(@errorName(err));
}
pub fn setLastErrorMessage(message: []const u8) void {
    @memset(last_error_buf[0..], 0);
    const len = @min(message.len, last_error_buf.len - 1);
    @memcpy(last_error_buf[0..len], message[0..len]);
    last_error_buf[len] = 0;
}

fn fail(message: []const u8) c_int {
    setLastErrorMessage(message);
    return -1;
}

fn failErr(err: anyerror) c_int {
    setLastError(err);
    return -1;
}

fn failQueryErr(err: anyerror) c_int {
    setLastError(err);
    return queryResult(-1);
}

fn validateOutStruct(comptime T: type, ptr: ?*T, null_msg: []const u8, small_msg: []const u8) ?*T {
    const out = ptr orelse {
        setLastErrorMessage(null_msg);
        return null;
    };
    if (out.struct_size < @sizeOf(T)) {
        setLastErrorMessage(small_msg);
        return null;
    }
    return out;
}

const QueryScope = struct {
    previous: ?*query_cancel.Request,

    fn enter(request: ?*query_cancel.Request) ?QueryScope {
        const req = request orelse {
            setLastErrorMessage("NullQueryRequest");
            return null;
        };
        const prev = query_cancel.current;
        query_cancel.current = req;
        return .{ .previous = prev };
    }

    fn deinit(self: QueryScope) void {
        query_cancel.current = self.previous;
    }
};

pub const Engine = struct {
    open: bool = false,
};

var active_engine: ?*Engine = null;

pub export fn ws_engine_create_v1() ?*Engine {
    const engine = allocator.create(Engine) catch {
        setLastErrorMessage("OutOfMemory");
        return null;
    };
    engine.* = .{};
    return engine;
}

pub export fn ws_engine_open_v1(engine: ?*Engine, db_path: ?[*:0]const u8) c_int {
    const eng = engine orelse return fail("NullEngine");
    const path = db_path orelse return fail("NullDatabasePath");
    lockMutations();
    defer mutation_mutex.unlock();
    if (active_engine) |current| {
        if (current != eng) return fail("EngineAlreadyOpen");
    }
    clap_provider.unload();
    semantic.reset();
    db.open(allocator, std.mem.span(path)) catch |err| {
        eng.open = false;
        if (active_engine == eng) active_engine = null;
        return failErr(err);
    };
    eng.open = true;
    active_engine = eng;
    return 0;
}

pub export fn ws_engine_close_v1(engine: ?*Engine) c_int {
    const eng = engine orelse return fail("NullEngine");
    lockMutations();
    defer mutation_mutex.unlock();
    if (!eng.open) return 0;
    clap_provider.unload();
    semantic.reset();
    db.close();
    eng.open = false;
    if (active_engine == eng) active_engine = null;
    return 0;
}

pub export fn ws_engine_destroy_v1(engine: ?*Engine) void {
    const eng = engine orelse return;
    _ = ws_engine_close_v1(eng);
    allocator.destroy(eng);
}

pub export fn ws_init(db_path: ?[*:0]const u8) c_int {
    const path = db_path orelse return fail("NullDatabasePath");
    lockMutations();
    defer mutation_mutex.unlock();
    if (active_engine) |current| {
        current.open = false;
        active_engine = null;
    }
    clap_provider.unload();
    semantic.reset();
    db.open(allocator, std.mem.span(path)) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_deinit() void {
    lockMutations();
    defer mutation_mutex.unlock();
    if (active_engine) |current| {
        current.open = false;
        active_engine = null;
    }
    // Provider references can outlive their initiating API call while ONNX is
    // running; detach and drain them before closing SQLite.
    clap_provider.unload();
    semantic.reset();
    db.close();
}

pub export fn ws_refinement_next_queue(cursor: ?*u32, ready_mask: u32) u32 {
    return refinement_schedule.next(cursor orelse return 0, ready_mask);
}

pub export fn ws_refinement_policy_evaluate_v1(input: ?*const @import("c").WSRefinementPolicyInput, out: ?*@import("c").WSRefinementPolicyDecision) c_int {
    const c = @import("c");
    const inp = input orelse return fail("NullPolicyInput");
    const dst = validateOutStruct(c.WSRefinementPolicyDecision, out, "NullPolicyDecision", "InvalidPolicyDecisionSize") orelse return -1;
    if (inp.struct_size != @sizeOf(c.WSRefinementPolicyInput) or inp.version != c.WS_REFINEMENT_POLICY_VERSION) return fail("InvalidPolicyInputVersion");
    const mode = std.enums.fromInt(refinement_schedule.Mode, inp.mode) orelse return fail("InvalidRefinementMode");
    const decision = refinement_schedule.evaluatePolicy(.{
        .mode = mode,
        .flags = inp.flags,
        .idle_seconds = inp.idle_seconds,
    });
    const out_size = dst.struct_size;
    dst.* = std.mem.zeroes(c.WSRefinementPolicyDecision);
    dst.struct_size = out_size;
    dst.version = c.WS_REFINEMENT_POLICY_VERSION;
    dst.blocker = @backingInt(decision.blocker);
    dst.idle_seconds_remaining = decision.idle_seconds_remaining;
    return 0;
}

pub export fn ws_refinement_estimator_create() ?*refinement_schedule.Estimator {
    const est = allocator.create(refinement_schedule.Estimator) catch {
        setLastErrorMessage("OutOfMemory");
        return null;
    };
    est.* = .{};
    return est;
}

pub export fn ws_refinement_estimator_destroy(estimator: ?*refinement_schedule.Estimator) void {
    const est = estimator orelse return;
    allocator.destroy(est);
}

pub export fn ws_refinement_estimator_record(estimator: ?*refinement_schedule.Estimator, queue: u32, items: i64, seconds: f64) void {
    const est = estimator orelse return;
    est.record(queue, items, seconds);
}

pub export fn ws_refinement_estimator_seconds_per_item(estimator: ?*const refinement_schedule.Estimator, queue: u32, out_seconds_per_item: ?*f64) c_int {
    const est = estimator orelse return -1;
    const dst = out_seconds_per_item orelse return -1;
    if (est.secondsPerItem(queue)) |value| {
        dst.* = value;
        return 1;
    }
    return 0;
}

pub export fn ws_refinement_schedule_create_v1() ?*refinement_schedule.Scheduler {
    const sched = allocator.create(refinement_schedule.Scheduler) catch {
        setLastErrorMessage("OutOfMemory");
        return null;
    };
    sched.* = .{};
    return sched;
}

pub export fn ws_refinement_schedule_destroy_v1(schedule: ?*refinement_schedule.Scheduler) void {
    const sched = schedule orelse return;
    allocator.destroy(sched);
}

pub export fn ws_refinement_schedule_next_v1(schedule: ?*refinement_schedule.Scheduler, ready_mask: u32, now_ms: i64) u32 {
    const sched = schedule orelse return 0;
    return sched.nextQueue(ready_mask, now_ms);
}

pub export fn ws_refinement_schedule_defer_v1(schedule: ?*refinement_schedule.Scheduler, queue: u32, until_ms: i64) void {
    const sched = schedule orelse return;
    sched.deferQueue(queue, until_ms);
}

pub export fn ws_refinement_schedule_deferred_mask_v1(schedule: ?*const refinement_schedule.Scheduler, now_ms: i64) u32 {
    const sched = schedule orelse return 0;
    return sched.deferredMask(now_ms);
}

pub export fn ws_refinement_schedule_reset_v1(schedule: ?*refinement_schedule.Scheduler, queue_mask: u32) void {
    const sched = schedule orelse return;
    sched.resetDeferrals(queue_mask);
}

pub export fn ws_refinement_status_v1(out: ?*@import("c").WSRefinementStatus) c_int {
    const c = @import("c");
    const dst = validateOutStruct(c.WSRefinementStatus, out, "NullRefinementStatus", "InvalidRefinementStatusSize") orelse return -1;
    const wf = db.waveforms.waveformCacheStatus() catch |err| return failErr(err);
    const wf_pending = db.waveforms.waveformWorkPending() catch |err| return failErr(err);
    const ac = acoustic.status() catch |err| return failErr(err);
    const sem = db.embeddings.semanticStatus() catch |err| return failErr(err);
    const out_size = dst.struct_size;
    dst.* = std.mem.zeroes(c.WSRefinementStatus);
    dst.struct_size = out_size;
    dst.version = c.WS_REFINEMENT_STATUS_VERSION;
    dst.waveform_ready = wf.universal_count;
    dst.waveform_pending = wf.pending_count;
    dst.waveform_failed = wf.failed_count;
    dst.acoustic_ready = ac.indexed;
    dst.acoustic_pending = ac.pending;
    dst.acoustic_failed = ac.failed;
    dst.semantic_ready = sem.embedded_count;
    dst.semantic_pending = sem.pending_count;
    dst.semantic_failed = sem.failed_count;
    dst.waveform_work_pending = @intFromBool(wf_pending);
    dst.semantic_available = @intFromBool(clap_provider.isLoaded());
    return 0;
}

pub const WS_INDEX_DEEP: u32 = 1;
pub const WS_INDEX_FAST: u32 = 2;
pub const WS_INDEX_PARALLEL: u32 = 4;
/// Workers behind `WS_INDEX_PARALLEL`; measured in BENCHMARKS.md.
const PARALLEL_SCAN_WORKERS = 4;

pub export fn ws_index_folder_ex(folder_id: c_int, path: ?[*:0]const u8, flags: u32) c_int {
    if (flags & ~(WS_INDEX_DEEP | WS_INDEX_FAST | WS_INDEX_PARALLEL) != 0 or flags & (WS_INDEX_DEEP | WS_INDEX_FAST) == (WS_INDEX_DEEP | WS_INDEX_FAST)) return fail("InvalidIndexFlags");
    return indexFolderExtended(folder_id, path, flags);
}

/// Rescans only `relative_dirs` below `path`; see `WS_CAP_SUBTREE_SCAN`.
pub export fn ws_index_subtrees_v1(folder_id: c_int, path: ?[*:0]const u8, relative_dirs: ?[*]const ?[*:0]const u8, count: u32, flags: u32) c_int {
    if (flags & ~(WS_INDEX_FAST | WS_INDEX_PARALLEL) != 0) return fail("InvalidIndexFlags");
    if (count == 0 or count > MAX_SUBTREES or relative_dirs == null) return fail("InvalidSubtree");
    var input: [MAX_SUBTREES][]const u8 = undefined;
    for (relative_dirs.?[0..count], input[0..count]) |raw, *subtree| {
        subtree.* = std.mem.span(raw orelse return fail("InvalidSubtree"));
    }
    const subtrees = search.normalizeSubtrees(allocator, input[0..count]) catch |err| return failErr(err);
    defer allocator.free(subtrees);
    return indexFolderWithSubtrees(folder_id, path, flags, subtrees);
}

const MAX_SUBTREES = 256;

pub fn indexFolderExtended(folder_id: c_int, path: ?[*:0]const u8, flags: u32) c_int {
    return indexFolderWithSubtrees(folder_id, path, flags, &.{});
}

fn indexFolderWithSubtrees(folder_id: c_int, path: ?[*:0]const u8, flags: u32, subtrees: []const []const u8) c_int {
    const path_ptr = path orelse return fail("NullFolderPath");
    if (folder_id < 0) return fail("InvalidFolderId");
    lockMutations();
    defer mutation_mutex.unlock();
    operations.begin(folder_id, flags & WS_INDEX_DEEP != 0) catch |err| return failErr(err);
    const operation_result = search.indexFolderWithOptions(allocator, folder_id, std.mem.span(path_ptr), .{
        .deep = flags & WS_INDEX_DEEP != 0,
        .fast = flags & WS_INDEX_FAST != 0,
        .cancel = operations.cancelToken(),
        .discovered = operations.discoveredCounter(),
        .subtrees = subtrees,
        .workers = if (flags & WS_INDEX_PARALLEL != 0) PARALLEL_SCAN_WORKERS else 1,
    });
    operations.finish(operation_result);
    operation_result catch |err| return failErr(err);
    packSemanticBlocks();
    return 0;
}

/// Repacks semantic search blocks after catalog or embedding changes. The
/// mutation already succeeded: like group rebuilding, a packing failure is
/// reported through the last error, and searches use the row scan meanwhile.
fn packSemanticBlocks() void {
    _ = db.embeddings.packSemanticBlocks() catch |err| setLastError(err);
}

pub export fn ws_cancel_indexing() c_int {
    const scan_active = operations.requestCancel();
    const derived_active = cancellation.cancel();
    return if (scan_active or derived_active) 1 else 0;
}

pub export fn ws_cancel_refinement() c_int {
    return if (cancellation.cancel()) 1 else 0;
}

pub export fn ws_operation_status(out: ?*WSOperationStatus) c_int {
    const result = validateOutStruct(WSOperationStatus, out, "NullStatus", "OperationStatusBufferTooSmall") orelse return -1;
    const status = operations.status();
    result.* = .{
        .struct_size = @sizeOf(WSOperationStatus),
        .version = types.WS_OPERATION_STATUS_VERSION,
        .active = if (status.active) 1 else 0,
        .cancel_requested = if (status.cancel_requested) 1 else 0,
        .deep = if (status.deep) 1 else 0,
        .folder_id = status.folder_id,
        .discovered_count = status.discovered,
        .completed_operations = status.completed_operations,
        .cancelled_operations = status.cancelled_operations,
        .failed_operations = status.failed_operations,
    };
    return 0;
}

pub export fn ws_integrity_check(flags: u32, out: ?*WSIntegrityReport) c_int {
    if (flags & ~@as(u32, 1) != 0) return fail("InvalidIntegrityFlags");
    const result = validateOutStruct(WSIntegrityReport, out, "NullIntegrityReport", "IntegrityReportBufferTooSmall") orelse return -1;
    const report = db.backup.integrityCheck(flags & 1 != 0) catch |err| return failErr(err);
    result.* = .{
        .struct_size = @sizeOf(WSIntegrityReport),
        .version = types.WS_INTEGRITY_REPORT_VERSION,
        .checks_run = report.checks_run,
        .errors_found = report.errors_found,
        .schema_version = @intCast(db.schemaVersion() catch db.SCHEMA_VERSION),
        .reserved = 0,
    };
    return if (report.errors_found == 0) 0 else 1;
}

pub export fn ws_backup_create(destination: ?[*:0]const u8) c_int {
    const path = destination orelse return fail("NullBackupPath");
    lockMutations();
    defer mutation_mutex.unlock();
    db.backup.backupTo(std.mem.span(path)) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_backup_compact(destination: ?[*:0]const u8) c_int {
    query_cancel.current = null;
    const path = destination orelse return fail("NullBackupPath");
    db.backup.compactTo(std.mem.span(path)) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_backup_restore(source: ?[*:0]const u8) c_int {
    const path = source orelse return fail("NullBackupPath");
    lockMutations();
    defer mutation_mutex.unlock();
    clap_provider.unload();
    semantic.reset();
    db.backup.restoreFrom(std.mem.span(path)) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_folder_count(folder_id: c_int) c_int {
    return db.countForFolder(folder_id) catch |err| return failErr(err);
}

pub export fn ws_remove_folder(folder_id: c_int) c_int {
    if (folder_id < 0) return fail("InvalidFolderId");
    lockMutations();
    defer mutation_mutex.unlock();
    db.removeFolder(folder_id) catch |err| return failErr(err);
    semantic.reset();
    acoustic.rebuildGroups(allocator) catch |err| setLastError(err);
    packSemanticBlocks();
    return 0;
}

pub export fn ws_duplicate_count(content_hash: i64) c_int {
    return db.duplicateCount(content_hash) catch |err| return failErr(err);
}

/// Copy one committed result without running a search. No borrowed buffers escape.
pub export fn ws_file_lookup_v1(file_id: c_int, out: ?*WSResult) c_int {
    if (file_id <= 0 or out == null) return fail("InvalidArgument");
    const row = (db.lookupFile(file_id, null) catch |err| return failErr(err)) orelse return 0;
    search.copyResult(&row, out.?);
    return 1;
}

pub export fn ws_file_lookup_path_v1(path: ?[*:0]const u8, out: ?*WSResult) c_int {
    if (path == null or out == null) return fail("InvalidArgument");
    const row = (db.lookupFile(0, std.mem.span(path.?)) catch |err| return failErr(err)) orelse return 0;
    search.copyResult(&row, out.?);
    return 1;
}

pub export fn ws_file_path_v1(file_id: c_int, out_buf: ?[*]u8, capacity: u64, out_required: ?*u64) c_int {
    const required_out = out_required orelse return fail("InvalidArgument");
    if (file_id <= 0 or (capacity > 0 and out_buf == null)) return fail("InvalidArgument");
    const path = (db.filePath(allocator, file_id) catch |err| return failErr(err)) orelse {
        required_out.* = 0;
        return 0;
    };
    defer allocator.free(path);
    const needed: u64 = @as(u64, path.len) + 1;
    required_out.* = needed;
    if (capacity < needed) return -2;
    const dst = out_buf orelse return fail("InvalidArgument");
    @memcpy(dst[0..path.len], path);
    dst[path.len] = 0;
    return 1;
}

pub export fn ws_selects_export_v1() ?[*:0]u8 {
    const bytes = db.selectsExport(allocator) catch |err| {
        setLastError(err);
        return null;
    };
    return bytes.ptr;
}
pub export fn ws_selects_json_free_v1(json: ?[*:0]u8) void {
    if (json) |ptr| allocator.free(std.mem.span(ptr));
}
fn selectsInput(json: ?[*]const u8, length: u64) ![]const u8 {
    if (json == null or length == 0 or length > selects.MAX_JSON) return error.InvalidSelectsJSON;
    return json.?[0..@intCast(length)];
}
pub export fn ws_selects_import_v1(json: ?[*]const u8, length: u64, out: ?*WSSelectsImportReport) c_int {
    const dst = validateOutStruct(WSSelectsImportReport, out, "InvalidSelectsReport", "InvalidSelectsReport") orelse return -1;
    const bytes = selectsInput(json, length) catch |err| return failErr(err);
    const report = db.selectsImport(allocator, bytes) catch |err| return failErr(err);
    dst.* = .{ .struct_size = @sizeOf(WSSelectsImportReport), .version = 1, .imported = report.imported, .merged = report.merged, .unresolved = report.unresolved, .conflicts = report.conflicts };
    return 0;
}
pub export fn ws_selects_seed_favourites_v1(json: ?[*]const u8, length: u64) c_int {
    const bytes = selectsInput(json, length) catch |err| return failErr(err);
    db.selectsSeed(allocator, bytes) catch |err| return failErr(err);
    return 0;
}
pub export fn ws_selects_edit_v1(file_id: c_int, kind: u32, name: ?[*:0]const u8, start_ms: i64, end_ms: i64, enabled: c_int) c_int {
    const k = std.enums.fromInt(selects.Kind, kind) orelse return fail("InvalidSelectsKind");
    if (file_id <= 0 or (enabled != 0 and enabled != 1) or (k != .favourite and name == null)) return fail("InvalidSelectsEdit");
    db.selectsEdit(file_id, k, if (name) |ptr| std.mem.span(ptr) else "", start_ms, end_ms, enabled == 1) catch |err| return failErr(err);
    return 0;
}
pub export fn ws_selects_rename_v1(kind: u32, old_name: ?[*:0]const u8, new_name: ?[*:0]const u8) c_int {
    const k = std.enums.fromInt(selects.Kind, kind) orelse return fail("InvalidSelectsKind");
    if (old_name == null or new_name == null) return fail("InvalidSelectsName");
    db.selectsRename(k, std.mem.span(old_name.?), std.mem.span(new_name.?)) catch |err| return failErr(err);
    return 0;
}
pub export fn ws_selects_relink_v1(id: ?[*:0]const u8, file_id: c_int) c_int {
    if (id == null or file_id <= 0) return fail("InvalidSelectsLink");
    db.selectsRelink(allocator, std.mem.span(id.?), file_id) catch |err| return failErr(err);
    return 0;
}
pub export fn ws_selects_remove_reference_v1(id: ?[*:0]const u8) c_int {
    if (id == null) return fail("InvalidSelectsID");
    db.selectsRemoveReference(std.mem.span(id.?)) catch |err| return failErr(err);
    return 0;
}
pub export fn ws_selects_list_v1(request: ?*query_cancel.Request, kind: u32, name: ?[*:0]const u8, folder: c_int, after_id: c_int, out: ?[*]WSResult, max: c_int) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    const k = std.enums.fromInt(selects.Kind, kind) orelse return fail("InvalidSelectsKind");
    if (folder < -1 or after_id < 0 or max < 0 or max > 1000 or (max > 0 and out == null) or (k != .favourite and name == null)) return fail("InvalidSelectsQuery");
    if (max == 0) return 0;
    const rows = db.selectsList(allocator, k, if (name) |ptr| std.mem.span(ptr) else "", if (folder == -1) null else folder, after_id, @intCast(max)) catch |err| return failQueryErr(err);
    defer allocator.free(rows);
    for (rows, 0..) |*row, i| search.copyResult(row, &out.?[i]);
    return queryResult(@intCast(rows.len));
}

pub export fn ws_category_list_v1(folder_id: c_int, out: ?[*]WSCategory, max_categories: c_int) c_int {
    if (folder_id < -1 or max_categories < 0 or max_categories > 753 or (max_categories > 0 and out == null)) return fail("InvalidCategoryArguments");
    if (max_categories == 0) return 0;
    const values = out.?[0..@intCast(max_categories)];
    for (values) |value| if (value.struct_size != @sizeOf(WSCategory)) return fail("InvalidCategorySize");
    return @intCast(db.categoryList(if (folder_id == -1) null else folder_id, values) catch |err| return failErr(err));
}

pub export fn ws_file_category_v1(file_id: c_int, out: ?*WSCategory) c_int {
    if (file_id <= 0) return fail("InvalidCategoryArguments");
    const dst = validateOutStruct(WSCategory, out, "InvalidCategoryArguments", "InvalidCategoryArguments") orelse return -1;
    const result = (db.fileCategory(file_id) catch |err| return failErr(err)) orelse return 0;
    dst.* = result;
    return 1;
}

pub export fn ws_file_metadata_v1(file_id: c_int, out: ?*WSFileMetadata) c_int {
    const result = validateOutStruct(WSFileMetadata, out, "NullMetadataOutput", "InvalidMetadataArguments") orelse return -1;
    if (file_id <= 0) return fail("InvalidMetadataArguments");
    const metadata = (db.fileMetadata(file_id) catch |err| return failErr(err)) orelse return 0;
    result.* = metadata;
    return 1;
}

pub export fn ws_file_identity_v1(file_id: c_int, out: ?*WSFileIdentity) c_int {
    const result = validateOutStruct(WSFileIdentity, out, "NullIdentityOutput", "InvalidIdentityArguments") orelse return -1;
    if (file_id <= 0) return fail("InvalidIdentityArguments");
    const identity = db.fileIdentity(file_id) catch |err| return failErr(err);
    result.* = .{ .struct_size = @sizeOf(WSFileIdentity), .version = 1, .file_id = file_id, .kind = @backingInt(identity.kind), .algorithm = @backingInt(identity.algorithm), .reserved = 0, .content_hash = identity.hash, .file_size = identity.size, .mtime_ns = identity.mtime_ns };
    return 0;
}

pub export fn ws_duplicate_verify_v1(request: ?*query_cancel.Request, file_id: c_int, out: ?*WSDuplicateVerification) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    const result = validateOutStruct(WSDuplicateVerification, out, "NullVerificationOutput", "InvalidVerificationArguments") orelse return -1;
    if (file_id <= 0) return fail("InvalidVerificationArguments");
    const verified = db.verifyDuplicates(file_id) catch |err| return failQueryErr(err);
    result.* = .{ .struct_size = @sizeOf(WSDuplicateVerification), .version = 1, .file_id = file_id, .candidate_count = verified.candidate_count, .verified_count = verified.verified_count, .reserved = 0, .source_bytes_read = verified.bytes_read };
    return queryResult(0);
}

pub export fn ws_fingerprint_storage_repack_v1(request: ?*query_cancel.Request, max_files: c_int, out: ?*WSFingerprintStorageResult) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    const result = validateOutStruct(WSFingerprintStorageResult, out, "NullStorageOutput", "InvalidStorageArguments") orelse return -1;
    if (max_files <= 0 or max_files > 1024) return fail("InvalidStorageArguments");
    const stored = db.repackFingerprints(allocator, @intCast(max_files)) catch |err| return failQueryErr(err);
    result.* = .{ .struct_size = @sizeOf(WSFingerprintStorageResult), .version = 1, .processed_count = stored.processed_count, .reserved = 0, .bytes_before = stored.bytes_before, .bytes_after = stored.bytes_after };
    return queryResult(0);
}

pub export fn ws_query_create() ?*query_cancel.Request {
    const request = allocator.create(query_cancel.Request) catch {
        setLastError(error.OutOfMemory);
        return null;
    };
    request.* = .{};
    return request;
}

pub export fn ws_query_cancel(request: ?*query_cancel.Request) void {
    if (request) |value| value.cancel();
}

pub export fn ws_query_destroy(request: ?*query_cancel.Request) void {
    if (request) |value| {
        value.clearLexical();
        allocator.destroy(value);
    }
}

fn queryResult(result: c_int) c_int {
    if (query_cancel.isCancelled()) {
        setLastError(error.Cancelled);
        return -2;
    }
    return result;
}

// The handle remains sticky across the lexical and hybrid stages. Each call
// restores TLS so subsequent legacy calls on this thread remain independent.
pub export fn ws_search_v2(request: ?*query_cancel.Request, query: ?[*:0]const u8, folder_id: c_int, out: ?[*]WSResult, max_results: c_int, flags: u32) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    if (flags > 1) return fail("InvalidSearchFlags");
    if (flags == 0) return queryResult(searchV1(query, folder_id, out, max_results));
    const text = query orelse return fail("NullQuery");
    if (max_results < 0 or folder_id < -1 or (max_results > 0 and out == null)) return fail("InvalidSearchArguments");
    if (max_results == 0) return queryResult(0);
    const count = search.search(allocator, std.mem.span(text), if (folder_id == -1) null else folder_id, out.?, @intCast(max_results)) catch |err| return failQueryErr(err);
    return queryResult(@intCast(count));
}

pub export fn ws_list_folder_v2(request: ?*query_cancel.Request, folder_id: c_int, out: ?[*]WSResult, max_results: c_int) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    return queryResult(listFolderV1(folder_id, out, max_results));
}

pub export fn ws_list_folder_page_v2(request: ?*query_cancel.Request, folder_id: c_int, after_name: ?[*:0]const u8, after_id: c_int, out: ?[*]WSResult, max_results: c_int) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    if (folder_id < 0 or after_id < 0 or max_results < 0 or max_results > 1000 or (after_name == null and after_id != 0) or (max_results > 0 and out == null)) return fail("InvalidPageArguments");
    if (max_results == 0) return 0;
    const name = if (after_name) |ptr| std.mem.span(ptr) else null;
    if (name) |text| if (text.len > 255) return fail("InvalidPageCursor");
    const count = search.listFolderPage(allocator, folder_id, name, after_id, out.?, @intCast(max_results)) catch |err| return failQueryErr(err);
    return queryResult(@intCast(count));
}

pub export fn ws_search_by_example_v2(request: ?*query_cancel.Request, path: ?[*:0]const u8, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    return queryResult(searchByExampleV1(path, folder_id, out, max_results));
}

pub export fn ws_search_by_example_pcm_v2(request: ?*query_cancel.Request, samples: ?[*]const f32, frames: u64, channels: u32, sample_rate: u32, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    const scope = QueryScope.enter(request) orelse return -1;
    defer scope.deinit();
    if (query_cancel.isCancelled()) return queryResult(0);
    return queryResult(searchByExamplePcmV1(samples, frames, channels, sample_rate, folder_id, out, max_results));
}

pub fn searchV1(query: ?[*:0]const u8, folder_id: c_int, out: ?[*]WSResult, max_results: c_int) c_int {
    const query_ptr = query orelse return fail("NullQuery");
    if (max_results < 0 or folder_id < -1) return fail("InvalidSearchArguments");
    if (max_results == 0) return 0;
    const out_ptr = out orelse return fail("NullResults");
    const query_slice = std.mem.span(query_ptr);
    if (query_slice.len > 4096) return failErr(error.QueryTooLong);
    const parsed = search.parseSearchQuery(query_slice);
    const target_folder = if (folder_id == -1) null else folder_id;
    const max: usize = @intCast(max_results);
    if (!parsed.impossible and !parsed.text.isEmpty() and clap_provider.canSearch()) {
        var embedding: [512]f32 = undefined;
        clap_provider.embedText(parsed.text.slice(), &embedding) catch |err| {
            if (err == error.Cancelled or query_cancel.isCancelled()) return queryResult(-1);
            // A provider failure must never remove lexical search availability,
            // but preserve the diagnostic for UI/logging.
            setLastError(err);
            return @intCast(search.search(allocator, query_slice, target_folder, out_ptr, max) catch |search_err| return failErr(search_err));
        };
        const hybrid = search.searchWithEmbedding(allocator, query_slice, &embedding, target_folder, out_ptr, max) catch |err| {
            if (err == error.Cancelled or query_cancel.isCancelled()) return queryResult(-1);
            setLastError(err);
            return @intCast(search.search(allocator, query_slice, target_folder, out_ptr, max) catch |search_err| return failErr(search_err));
        };
        return @intCast(hybrid);
    }
    return @intCast(search.search(allocator, query_slice, target_folder, out_ptr, max) catch |err| return failErr(err));
}

// Cheap capability check; never count the semantic catalog on a keystroke.
pub export fn ws_search_needs_refinement(query: ?[*:0]const u8) c_int {
    const text = query orelse return 0;
    const bytes = std.mem.span(text);
    if (bytes.len > 4096 or !clap_provider.canSearch()) return 0;
    const parsed = search.parseSearchQuery(bytes);
    return @intFromBool(!parsed.impossible and !parsed.text.isEmpty());
}

pub export fn ws_clap_load(runtime_library_path: ?[*:0]const u8, model_dir: ?[*:0]const u8, intra_op_threads: c_int) c_int {
    const runtime_ptr = runtime_library_path orelse return fail("NullRuntimeLibraryPath");
    const model_ptr = model_dir orelse return fail("NullModelDirectory");
    if (intra_op_threads <= 0 or intra_op_threads > std.math.maxInt(u31)) return fail("InvalidThreadCount");
    lockMutations();
    defer mutation_mutex.unlock();
    clap_provider.load(std.mem.span(runtime_ptr), std.mem.span(model_ptr), @intCast(intra_op_threads)) catch |err| return failErr(err);
    semantic.reset();
    return 0;
}

pub export fn ws_clap_unload() void {
    lockMutations();
    defer mutation_mutex.unlock();
    clap_provider.unload();
}

pub export fn ws_refinement_generation() u64 {
    return cancellation.currentGeneration();
}

pub export fn ws_clap_index_pending_v2(folder_id: c_int, max_files: c_int, expected_generation: u64) c_int {
    return clapIndexPending(folder_id, max_files, expected_generation);
}

pub fn clapIndexPending(folder_id: c_int, max_files: c_int, expected_generation: ?u64) c_int {
    if (folder_id < -1 or max_files < 0) return fail("InvalidIndexArguments");
    lockMutations();
    defer mutation_mutex.unlock();
    const result = if (expected_generation) |generation|
        clap_provider.indexPendingExpected(allocator, if (folder_id == -1) null else folder_id, @intCast(max_files), generation)
    else
        clap_provider.indexPending(allocator, if (folder_id == -1) null else folder_id, @intCast(max_files));
    const value = result catch |err| return failErr(err);
    semantic.reset();
    packSemanticBlocks();
    if (value.successful > std.math.maxInt(c_int)) return fail("IndexCountOverflow");
    return @intCast(value.successful);
}

pub export fn ws_semantic_model_set(model_key: ?[*:0]const u8, dimension: c_int) c_int {
    const key_ptr = model_key orelse return fail("NullModelKey");
    if (dimension <= 0 or dimension > vector.MAX_DIMENSION) return fail("InvalidDimension");
    lockMutations();
    defer mutation_mutex.unlock();
    if (clap_provider.isLoaded()) return fail("ProviderLoaded");
    _ = db.embeddings.setSemanticModel(std.mem.span(key_ptr), @intCast(dimension)) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_semantic_embedding_upsert(file_id: c_int, content_hash: i64, values: ?[*]const f32, dimension: c_int) c_int {
    const vector_ptr = values orelse return fail("NullVector");
    if (file_id <= 0 or dimension <= 0 or dimension > vector.MAX_DIMENSION) return fail("InvalidDimensionOrFileId");
    db.embeddings.upsertSemanticEmbedding(allocator, file_id, content_hash, vector_ptr[0..@intCast(dimension)]) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_search_with_embedding(
    query: ?[*:0]const u8,
    query_vector: ?[*]const f32,
    dimension: c_int,
    folder_id: c_int,
    out: ?[*]WSResult,
    max_results: c_int,
) c_int {
    const query_ptr = query orelse return fail("NullQuery");
    const vector_ptr = query_vector orelse return fail("NullVector");
    if (dimension <= 0 or dimension > vector.MAX_DIMENSION or max_results < 0 or folder_id < -1) return fail("InvalidSearchArguments");
    if (max_results == 0) return 0;
    const out_ptr = out orelse return fail("NullResults");
    const n = search.searchWithEmbedding(
        allocator,
        std.mem.span(query_ptr),
        vector_ptr[0..@intCast(dimension)],
        if (folder_id == -1) null else folder_id,
        out_ptr,
        @intCast(max_results),
    ) catch |err| return failErr(err);
    return @intCast(n);
}

pub export fn ws_semantic_status(out: ?*WSSemanticStatus) c_int {
    const result = validateOutStruct(WSSemanticStatus, out, "NullStatus", "SemanticStatusBufferTooSmall") orelse return -1;
    const status = db.embeddings.semanticStatus() catch |err| return failErr(err);
    result.* = .{
        .struct_size = @sizeOf(WSSemanticStatus),
        .version = types.WS_SEMANTIC_STATUS_VERSION,
        .active = if (status.active) 1 else 0,
        .dimension = @intCast(status.dimension),
        .model_id = status.model_id,
        .generation = status.generation,
        .embedded_count = status.embedded_count,
        .pending_count = status.pending_count,
        .model_key = status.model_key,
        .failed_count = status.failed_count,
        .provider_loaded = if (clap_provider.isLoaded()) 1 else 0,
    };
    return 0;
}

pub fn listFolderV1(folder_id: c_int, out: ?[*]WSResult, max_results: c_int) c_int {
    if (max_results < 0 or folder_id < 0) return fail("InvalidListArguments");
    if (max_results == 0) return 0;
    const out_ptr = out orelse return fail("NullResults");
    return @intCast(search.listFolder(allocator, folder_id, out_ptr, @intCast(max_results)) catch |err| return failErr(err));
}

pub export fn ws_acoustic_index_pending_v2(folder_id: c_int, max_files: c_int, expected_generation: u64) c_int {
    return acousticIndexPending(folder_id, max_files, expected_generation);
}

pub fn acousticIndexPending(folder_id: c_int, max_files: c_int, expected_generation: ?u64) c_int {
    if (folder_id < -1 or max_files < 0) return fail("InvalidIndexArguments");
    lockMutations();
    defer mutation_mutex.unlock();
    const result = if (expected_generation) |generation|
        acoustic.indexPendingExpected(allocator, if (folder_id == -1) null else folder_id, @intCast(max_files), generation)
    else
        acoustic.indexPending(allocator, if (folder_id == -1) null else folder_id, @intCast(max_files));
    const value = result catch |err| return failErr(err);
    if (value.successful > std.math.maxInt(c_int)) return fail("IndexCountOverflow");
    return @intCast(value.successful);
}

pub export fn ws_acoustic_status(out: ?*WSAcousticStatus) c_int {
    const result = validateOutStruct(WSAcousticStatus, out, "NullStatus", "AcousticStatusBufferTooSmall") orelse return -1;
    const status = acoustic.status() catch |err| return failErr(err);
    result.* = .{
        .struct_size = @sizeOf(WSAcousticStatus),
        .version = types.WS_ACOUSTIC_STATUS_VERSION,
        .indexed_count = status.indexed,
        .pending_count = status.pending,
        .failed_count = status.failed,
    };
    return 0;
}

fn validateExampleResults(out: ?[*]WSExampleResult, max_results: c_int) ?[*]WSExampleResult {
    const output = out orelse {
        setLastErrorMessage("NullResults");
        return null;
    };
    const max: usize = @intCast(max_results);
    if (max > std.math.maxInt(usize) / @sizeOf(WSExampleResult)) {
        setLastErrorMessage("ResultSizeOverflow");
        return null;
    }
    for (output[0..max]) |*item| if (item.struct_size != @sizeOf(WSExampleResult)) {
        setLastErrorMessage("ExampleResultBufferTooSmall");
        return null;
    };
    return output;
}

pub fn searchByExampleV1(path: ?[*:0]const u8, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    const path_ptr = path orelse return fail("NullAudioPath");
    if (folder_id < -1 or max_results < 0) return fail("InvalidSearchArguments");
    if (max_results == 0) return 0;
    const output = validateExampleResults(out, max_results) orelse return -1;
    const matches = acoustic.searchPath(allocator, std.mem.span(path_ptr), if (folder_id == -1) null else folder_id, @intCast(max_results)) catch |err| return failErr(err);
    defer allocator.free(matches);
    fillExampleResults(matches, output);
    return @intCast(matches.len);
}

pub fn searchByExamplePcmV1(samples: ?[*]const f32, frames: u64, channels: u32, sample_rate: u32, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    const pcm = samples orelse return fail("NullPcm");
    if (frames == 0 or frames > std.math.maxInt(usize) or channels == 0 or channels > clap_audio.MAX_CHANNELS or sample_rate == 0 or frames > @as(u64, sample_rate) * clap_audio.MAX_EXTERNAL_PCM_SECONDS or folder_id < -1 or max_results < 0) return fail("InvalidPcmSearchArguments");
    if (max_results == 0) return 0;
    const output = validateExampleResults(out, max_results) orelse return -1;
    const sample_count = std.math.mul(usize, @intCast(frames), @intCast(channels)) catch return fail("PcmSizeOverflow");
    if (sample_count > std.math.maxInt(usize) / @sizeOf(f32)) return fail("PcmSizeOverflow");
    const matches = acoustic.searchPcm(allocator, pcm[0..sample_count], @intCast(frames), @intCast(channels), sample_rate, if (folder_id == -1) null else folder_id, @intCast(max_results)) catch |err| return failErr(err);
    defer allocator.free(matches);
    fillExampleResults(matches, output);
    return @intCast(matches.len);
}

fn fillExampleResults(matches: []const acoustic.SearchResult, output: [*]WSExampleResult) void {
    for (matches, output[0..matches.len]) |match, *dest| dest.* = .{
        .struct_size = @sizeOf(WSExampleResult),
        .version = types.WS_EXAMPLE_RESULT_VERSION,
        .result = candidateResult(&match.candidate),
        .fused_score = match.fused_score,
        .fingerprint_score_ppm = match.fingerprint_score_ppm,
        .fingerprint_votes = match.fingerprint_votes,
        .offset_ms = @intCast(@divTrunc(@as(i64, match.offset_frames) * fingerprint.HOP_SIZE * 1000, clap_audio.FINGERPRINT_SAMPLE_RATE)),
        .embedding_rank = if (match.embedding_rank) |rank| @intCast(rank) else -1,
        .acoustic_group_id = match.group_id,
    };
}

pub export fn ws_search_by_example_id_v1(request: ?*query_cancel.Request, file_id: c_int, folder_id: c_int, out: ?[*]WSExampleResult, max_results: c_int) c_int {
    const results = out orelse return fail("NullResults");
    if (file_id <= 0 or max_results < 0) return fail("InvalidExampleArguments");
    const max: usize = @intCast(max_results);
    for (results[0..max]) |item| if (item.struct_size != @sizeOf(WSExampleResult)) return fail("InvalidExampleResultSize");
    const previous = query_cancel.current;
    query_cancel.current = request;
    defer query_cancel.current = previous;
    if (query_cancel.isCancelled()) return -2;
    const matches = (acoustic.searchByFileId(allocator, file_id, if (folder_id >= 0) folder_id else null, max) catch |err| {
        if (err == error.Cancelled) return -2;
        return failErr(err);
    }) orelse return -3;
    defer allocator.free(matches);
    const count = @min(matches.len, max);
    fillExampleResults(matches[0..count], results);
    return @intCast(count);
}

pub export fn ws_acoustic_group(file_id: c_int, out: ?*WSAcousticGroup) c_int {
    const result = validateOutStruct(WSAcousticGroup, out, "NullGroup", "InvalidGroupArguments") orelse return -1;
    if (file_id <= 0) return fail("InvalidGroupArguments");
    const info = (acoustic.groupInfo(allocator, file_id) catch |err| return failErr(err)) orelse return fail("FingerprintNotFound");
    result.* = .{
        .struct_size = @sizeOf(WSAcousticGroup),
        .version = types.WS_ACOUSTIC_GROUP_VERSION,
        .file_id = file_id,
        .member_count = info.member_count,
        .group_id = info.group_id,
        .confidence_ppm = info.confidence_ppm,
        .reserved = 0,
    };
    return 0;
}

pub export fn ws_acoustic_flush_groups_v1() c_int {
    const rebuilt = acoustic.rebuildGroupsIfDirty(allocator) catch |err| return failErr(err);
    return if (rebuilt) 1 else 0;
}

fn candidateResult(candidate: *const db.Candidate) WSResult {
    return .{
        .file_id = candidate.file_id,
        .folder_id = candidate.folder_id,
        .path = candidate.path,
        .name = candidate.name,
        .duration_ms = candidate.duration_ms,
        .content_hash = candidate.content_hash,
    };
}

fn waveformStatus(err: anyerror) c_int {
    setLastError(err);
    return switch (err) {
        error.InvalidArgument => -100,
        error.UnsupportedVersion => -101,
        error.InvalidState => -102,
        error.UnsupportedBackend => -103,
        error.OutOfMemory => -104,
        error.Cancelled => -105,
        error.FrameCountMismatch => -106,
        error.BufferTooSmall => -107,
        error.CorruptWvt3 => -108,
        else => -100,
    };
}

fn waveformAnalyzer(handle: *anyopaque) *waveform.Analyzer {
    return @ptrCast(@alignCast(handle));
}

fn waveformResult(handle: *const anyopaque) *const waveform.Result {
    return @ptrCast(@alignCast(handle));
}

pub export fn ws_waveform_analyzer_create_v1(config: ?*const WSWaveformAnalyzerConfig, out_analyzer: ?*?*anyopaque) c_int {
    const output = out_analyzer orelse return waveformStatus(error.InvalidArgument);
    output.* = null;
    const value = config orelse return waveformStatus(error.InvalidArgument);
    const analyzer = waveform.Analyzer.create(allocator, value.*) catch |err| return waveformStatus(err);
    output.* = @ptrCast(analyzer);
    return 0;
}

pub export fn ws_waveform_analyzer_push_v1(handle: ?*anyopaque, buffer: ?*const WSWaveformPCMBuffer) c_int {
    const analyzer = waveformAnalyzer(handle orelse return waveformStatus(error.InvalidArgument));
    const value = buffer orelse return waveformStatus(error.InvalidArgument);
    analyzer.push(value.*) catch |err| return waveformStatus(err);
    return 0;
}

pub export fn ws_waveform_analyzer_cancel(handle: ?*anyopaque) c_int {
    const analyzer = waveformAnalyzer(handle orelse return waveformStatus(error.InvalidArgument));
    analyzer.cancel();
    return 0;
}

pub export fn ws_waveform_analyzer_finish_v1(handle: ?*anyopaque, out_result: ?*?*anyopaque) c_int {
    const output = out_result orelse return waveformStatus(error.InvalidArgument);
    output.* = null;
    const analyzer = waveformAnalyzer(handle orelse return waveformStatus(error.InvalidArgument));
    const result = analyzer.finish() catch |err| return waveformStatus(err);
    output.* = @ptrCast(result);
    return 0;
}

pub export fn ws_waveform_analyzer_destroy(handle: ?*anyopaque) void {
    if (handle) |value| waveformAnalyzer(value).deinit();
}

pub export fn ws_waveform_result_create_v1(info: ?*const WSWaveformResultInfo, peaks: ?[*]const WSWaveformPeak, peak_count: u64, out_result: ?*?*anyopaque) c_int {
    const output = out_result orelse return waveformStatus(error.InvalidArgument);
    output.* = null;
    if (peak_count > std.math.maxInt(usize)) return waveformStatus(error.InvalidArgument);
    const values = if (peak_count == 0)
        &[_]WSWaveformPeak{}
    else
        (peaks orelse return waveformStatus(error.InvalidArgument))[0..@intCast(peak_count)];
    const result = waveform.resultFromHost(allocator, (info orelse return waveformStatus(error.InvalidArgument)).*, values) catch |err| return waveformStatus(err);
    output.* = @ptrCast(result);
    return 0;
}

pub export fn ws_waveform_result_info_v1(handle: ?*const anyopaque, out_info: ?*WSWaveformResultInfo) c_int {
    const output = out_info orelse return waveformStatus(error.InvalidArgument);
    if (output.struct_size != @sizeOf(WSWaveformResultInfo) or output.version != types.WS_WAVEFORM_RESULT_INFO_VERSION) return waveformStatus(error.UnsupportedVersion);
    waveformResult(handle orelse return waveformStatus(error.InvalidArgument)).fillInfo(output);
    return 0;
}

pub export fn ws_waveform_result_copy_level_v1(handle: ?*const anyopaque, level_index: u32, out_peaks: ?[*]WSWaveformPeak, capacity: u64, required: ?*u64) c_int {
    const needed = required orelse return waveformStatus(error.InvalidArgument);
    const result = waveformResult(handle orelse return waveformStatus(error.InvalidArgument));
    if (level_index >= result.levels.len) return waveformStatus(error.InvalidArgument);
    const level = result.levels[level_index];
    const count: u64 = @intCast(level.bucket_count * level.rendered_channels);
    needed.* = count;
    if (out_peaks == null and capacity == 0) return 0;
    if (capacity < count) return waveformStatus(error.BufferTooSmall);
    if (count == 0) return 0;
    const output = out_peaks orelse return waveformStatus(error.InvalidArgument);
    for (0..level.rendered_channels) |channel| for (0..level.bucket_count) |bucket| {
        const index = channel * level.bucket_count + bucket;
        const offset = index * 2;
        output[index] = .{
            .minimum = waveform.muDecode(level.codes[offset]) catch return waveformStatus(error.CorruptWvt3),
            .maximum = waveform.muDecode(level.codes[offset + 1]) catch return waveformStatus(error.CorruptWvt3),
        };
    };
    return 0;
}

pub export fn ws_waveform_result_serialize_wvt3_v1(handle: ?*const anyopaque, tier: u32, out_bytes: ?[*]u8, capacity: u64, required: ?*u64) c_int {
    const needed = required orelse return waveformStatus(error.InvalidArgument);
    const result = waveformResult(handle orelse return waveformStatus(error.InvalidArgument));
    const size = waveform.serializedSize(result, tier) catch |err| return waveformStatus(err);
    needed.* = size;
    if (out_bytes == null and capacity == 0) return 0;
    if (capacity < size) return waveformStatus(error.BufferTooSmall);
    if (size == 0) return 0;
    const output = out_bytes orelse return waveformStatus(error.InvalidArgument);
    _ = waveform.serialize(result, tier, output[0..size]) catch |err| return waveformStatus(err);
    return 0;
}

pub export fn ws_waveform_result_deserialize_wvt3_v1(bytes: ?[*]const u8, size: u64, out_result: ?*?*anyopaque) c_int {
    const output = out_result orelse return waveformStatus(error.InvalidArgument);
    output.* = null;
    if (size == 0 or size > 4 * 1024 * 1024 or size > std.math.maxInt(usize)) return waveformStatus(error.InvalidArgument);
    const input = (bytes orelse return waveformStatus(error.InvalidArgument))[0..@intCast(size)];
    const result = waveform.deserialize(allocator, input) catch |err| return waveformStatus(err);
    output.* = @ptrCast(result);
    return 0;
}

pub export fn ws_waveform_result_destroy(handle: ?*anyopaque) void {
    if (handle) |value| {
        const result: *waveform.Result = @ptrCast(@alignCast(value));
        result.deinit();
    }
}

const MAX_WAVEFORM_TIER_BYTES: usize = 4 * 1024 * 1024;
pub const WS_WAVEFORM_TIER_UNIVERSAL: u32 = 1;
pub const WS_WAVEFORM_TIER_DETAILED: u32 = 2;

fn waveformTierIsDetailed(tier: u32) !bool {
    return switch (tier) {
        WS_WAVEFORM_TIER_UNIVERSAL => false,
        WS_WAVEFORM_TIER_DETAILED => true,
        else => error.InvalidWaveformTier,
    };
}

pub export fn ws_waveform_identity_refresh(file_id: c_int, content_hash: i64, file_size: i64, mtime_ns: i64) c_int {
    const refreshed = db.waveforms.refreshLegacyWaveformIdentity(file_id, content_hash, file_size, mtime_ns) catch |err| return failErr(err);
    if (!refreshed) return fail("StaleWaveformIdentity");
    return 0;
}

pub export fn ws_waveform_tier_size(file_id: c_int, tier: u32) i64 {
    if (file_id <= 0) return fail("InvalidFileId");
    const detailed = waveformTierIsDetailed(tier) catch |err| return failErr(err);
    const size = (db.waveforms.waveformTierBlobSize(file_id, detailed, MAX_WAVEFORM_TIER_BYTES) catch |err| return failErr(err)) orelse return 0;
    return @intCast(size);
}

pub export fn ws_waveform_tier_load(file_id: c_int, tier: u32, out_bytes: ?[*]u8, capacity: u64) c_int {
    if (file_id <= 0 or capacity > MAX_WAVEFORM_TIER_BYTES or capacity > std.math.maxInt(usize)) return fail("InvalidWaveformTierLoad");
    const detailed = waveformTierIsDetailed(tier) catch |err| return failErr(err);
    const output = out_bytes orelse return fail("NullWaveformTierBuffer");
    const loaded = (db.waveforms.loadWaveformTierBlob(file_id, detailed, output[0..@intCast(capacity)]) catch |err| return failErr(err)) orelse return 0;
    return @intCast(loaded);
}

pub export fn ws_waveform_tiers_store(
    file_id: c_int,
    content_hash: i64,
    file_size: i64,
    mtime_ns: i64,
    codec_version: u32,
    universal_bytes: ?[*]const u8,
    universal_size: u64,
    detailed_bytes: ?[*]const u8,
    detailed_size: u64,
) c_int {
    if (file_id <= 0 or codec_version == 0 or codec_version > std.math.maxInt(i32) or universal_size == 0 or universal_size > MAX_WAVEFORM_TIER_BYTES or detailed_size > MAX_WAVEFORM_TIER_BYTES or universal_size > std.math.maxInt(usize) or detailed_size > std.math.maxInt(usize)) return fail("InvalidWaveformTierStore");
    const universal_ptr = universal_bytes orelse return fail("NullUniversalWaveformBytes");
    const detailed: ?[]const u8 = if (detailed_size == 0) null else (detailed_bytes orelse return fail("NullDetailedWaveformBytes"))[0..@intCast(detailed_size)];
    // Complete native waveform analysis can establish move identity for formats
    // without a core decoder too. Keep this optional I/O outside the DB lock.
    const proof_cancel = cancellation.begin();
    defer cancellation.end();
    db.captureMoveIdentity(file_id, content_hash, proof_cancel) catch |err| {
        if (err == error.Cancelled) return failErr(err);
    };
    db.waveforms.storeWaveformTiers(file_id, content_hash, file_size, mtime_ns, @intCast(codec_version), universal_ptr[0..@intCast(universal_size)], detailed) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_waveform_tier_touch(file_id: c_int, tier: u32) c_int {
    if (file_id <= 0 or tier != WS_WAVEFORM_TIER_DETAILED) return fail("InvalidWaveformTierTouch");
    db.waveforms.touchDetailedWaveform(file_id) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_host_audio_set_enabled(enabled: c_int) c_int {
    lockMutations();
    defer mutation_mutex.unlock();
    host_audio.setEnabled(enabled != 0) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_host_audio_next(folder_id: c_int, after_file_id: c_int, out: ?*WSHostAudioItem) c_int {
    const result = validateOutStruct(WSHostAudioItem, out, "NullHostAudioItem", "InvalidHostAudioArguments") orelse return -1;
    if (folder_id < -1 or after_file_id < 0) return fail("InvalidHostAudioArguments");
    var after = after_file_id;
    while (true) {
        var item = (host_audio.next(allocator, if (folder_id == -1) null else folder_id, after) catch |err| return failErr(err)) orelse return 0;
        defer item.deinit(allocator);
        after = item.file_id;
        if (item.path.len >= result.path.len) {
            // A truncated path would name another file; nothing can decode it.
            lockMutations();
            defer mutation_mutex.unlock();
            host_audio.fail(allocator, item.file_id, item.content_hash, item.needs, "PathTooLong") catch |err| return failErr(err);
            continue;
        }
        result.* = std.mem.zeroes(WSHostAudioItem);
        result.struct_size = @sizeOf(WSHostAudioItem);
        result.version = types.WS_HOST_AUDIO_ITEM_VERSION;
        result.file_id = item.file_id;
        result.needs = @bitCast(item.needs);
        result.content_hash = item.content_hash;
        @memcpy(result.path[0..item.path.len], item.path);
        return 1;
    }
}

pub export fn ws_host_audio_begin(file_id: c_int, content_hash: i64, needs: u32, frames: i64, channels: u32, sample_rate: u32) ?*anyopaque {
    if (file_id <= 0 or frames <= 0 or channels == 0 or channels > std.math.maxInt(u16) or needs & ~(types.WS_HOST_AUDIO_FINGERPRINT | types.WS_HOST_AUDIO_SEMANTIC) != 0) {
        setLastErrorMessage("InvalidPcmContract");
        return null;
    }
    return host_audio.Session.create(allocator, file_id, content_hash, @bitCast(needs), @intCast(frames), @intCast(channels), sample_rate) catch |err| {
        setLastError(err);
        return null;
    };
}

/// Returns 0, -1 on error, or -2 when the frames exceed the declared length.
pub export fn ws_host_audio_push(session: ?*anyopaque, interleaved: ?[*]const f32, frames: i64) c_int {
    const self: *host_audio.Session = @ptrCast(@alignCast(session orelse return fail("NullHostAudioSession")));
    if (frames < 0 or (frames > 0 and interleaved == null) or @as(u64, @intCast(@max(frames, 0))) > std.math.maxInt(usize) / @as(usize, self.stream.channels)) return fail("InvalidPcmContract");
    const samples: []const f32 = if (frames == 0) &.{} else interleaved.?[0 .. @as(usize, @intCast(frames)) * self.stream.channels];
    self.push(samples) catch |err| {
        setLastError(err);
        return if (err == error.HostAudioLengthMismatch) -2 else -1;
    };
    return 0;
}

/// Publishes and frees the session. Returns the published WS_HOST_AUDIO_*
/// bits, -1 on error, or -2 when fewer frames than declared arrived.
pub export fn ws_host_audio_finish(session: ?*anyopaque, expected_generation: u64) c_int {
    const self: *host_audio.Session = @ptrCast(@alignCast(session orelse return fail("NullHostAudioSession")));
    defer self.destroy();
    lockMutations();
    defer mutation_mutex.unlock();
    const published = self.finish(expected_generation) catch |err| {
        setLastError(err);
        return if (err == error.HostAudioLengthMismatch) -2 else -1;
    };
    if (published.semantic) {
        semantic.reset();
        packSemanticBlocks();
    }
    return @intCast(@as(u32, @bitCast(published)));
}

pub export fn ws_host_audio_cancel(session: ?*anyopaque) void {
    const self: *host_audio.Session = @ptrCast(@alignCast(session orelse return));
    self.destroy();
}

pub export fn ws_host_audio_fail(file_id: c_int, content_hash: i64, needs: u32, detail: ?[*:0]const u8) c_int {
    if (file_id <= 0 or needs & ~(types.WS_HOST_AUDIO_FINGERPRINT | types.WS_HOST_AUDIO_SEMANTIC) != 0) return fail("InvalidHostAudioArguments");
    lockMutations();
    defer mutation_mutex.unlock();
    host_audio.fail(allocator, file_id, content_hash, @bitCast(needs), if (detail) |text| std.mem.span(text) else "HostDecodeFailed") catch |err| return failErr(err);
    return 0;
}

pub export fn ws_waveform_work_claim_v2(out: ?*WSWaveformWorkClaim) c_int {
    const result = validateOutStruct(WSWaveformWorkClaim, out, "NullWaveformWorkClaim", "WaveformWorkClaimBufferTooSmall") orelse return -1;
    var item = (db.waveforms.nextWaveformWork(allocator) catch |err| return failErr(err)) orelse return 0;
    defer item.deinit(allocator);
    result.* = std.mem.zeroes(WSWaveformWorkClaim);
    result.struct_size = @sizeOf(WSWaveformWorkClaim);
    result.version = types.WS_WAVEFORM_WORK_CLAIM_VERSION;
    result.file_id = item.file_id;
    result.content_hash = item.content_hash;
    result.file_size = item.file_size;
    result.mtime_ns = item.mtime_ns;
    result.claim_token = item.claim_token;
    result.claim_until_ns = item.claim_until_ns;
    const length = @min(item.path.len, result.path.len - 1);
    @memcpy(result.path[0..length], item.path[0..length]);
    return 1;
}

pub export fn ws_waveform_work_renew(file_id: c_int, claim_token: u64) c_int {
    if (file_id <= 0 or claim_token == 0) return fail("InvalidWaveformWorkClaim");
    db.waveforms.renewWaveformWork(file_id, claim_token) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_waveform_work_release(file_id: c_int, claim_token: u64) c_int {
    if (file_id <= 0 or claim_token == 0) return fail("InvalidWaveformWorkClaim");
    db.waveforms.releaseWaveformWork(file_id, claim_token) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_waveform_work_pending() c_int {
    return if (db.waveforms.waveformWorkPending() catch |err| return failErr(err)) 1 else 0;
}

pub export fn ws_waveform_work_fail_v2(file_id: c_int, content_hash: i64, file_size: i64, mtime_ns: i64, claim_token: u64, permanent: c_int, detail: ?[*:0]const u8) c_int {
    const detail_ptr = detail orelse return fail("NullWaveformFailureDetail");
    if (file_id <= 0 or claim_token == 0) return fail("InvalidWaveformWorkClaim");
    db.waveforms.recordWaveformFailure(file_id, content_hash, file_size, mtime_ns, claim_token, permanent != 0, std.mem.span(detail_ptr)) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_waveform_cache_status(out: ?*WSWaveformCacheStatus) c_int {
    const result = validateOutStruct(WSWaveformCacheStatus, out, "NullWaveformCacheStatus", "WaveformCacheStatusBufferTooSmall") orelse return -1;
    const status = db.waveforms.waveformCacheStatus() catch |err| return failErr(err);
    result.* = .{
        .struct_size = @sizeOf(WSWaveformCacheStatus),
        .version = types.WS_WAVEFORM_CACHE_STATUS_VERSION,
        .universal_count = status.universal_count,
        .detailed_count = status.detailed_count,
        .pending_count = status.pending_count,
        .failed_count = status.failed_count,
        .universal_bytes = status.universal_bytes,
        .detailed_bytes = status.detailed_bytes,
        .detailed_budget_bytes = status.detailed_budget_bytes,
    };
    return 0;
}

pub export fn ws_waveform_cache_set_detailed_budget(bytes: i64) c_int {
    db.waveforms.setWaveformDetailedBudget(bytes) catch |err| return failErr(err);
    return 0;
}

pub export fn ws_waveform_cache_clear() c_int {
    lockMutations();
    defer mutation_mutex.unlock();
    db.waveforms.clearWaveformCache() catch |err| return failErr(err);
    return 0;
}

pub export fn ws_last_error_message() [*:0]const u8 {
    return &last_error_buf;
}

// Independent, bounded PCM analysis: no catalog, model, or retained input.
pub export fn ws_spectrum_column_v1(planes: ?[*]const ?[*]const f32, channels: u32, frames: u32, output: ?[*]f32, capacity: u32) c_int {
    if (channels == 0 or channels > 32 or frames == 0 or frames > 1024 or capacity < 513 or planes == null or output == null) return failErr(error.InvalidSpectrumBuffer);
    spectrum.column(allocator, planes.?[0..channels], frames, output.?[0..513]) catch |err| return failErr(err);
    return 0;
}
