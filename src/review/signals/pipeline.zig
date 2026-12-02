const std = @import("std");
const nav_index = @import("../../nav/nav_index.zig");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const signals_config = @import("config.zig");
const signals_schema = @import("schema.zig");
const scorer = @import("scorer.zig");
const ts_metrics = @import("ts_metrics.zig");
const ts_runtime = @import("ts_runtime.zig");

pub const ChurnEntry = struct {
    path: []const u8,
    touches: u32,
    isHotspot: bool,
};

pub const HistoryAnalysis = struct {
    available: bool = false,
    churn: []const ChurnEntry = &.{},
    missing_co_changes: []const signals_schema.MissingCoChange = &.{},
};

pub const FileHeuristic = struct {
    path: []const u8,
    noiseKind: ?signals_schema.NoiseKind = null,
    highRiskPathCategory: ?signals_schema.HighRiskPathKind = null,
    hasMatchingTestChange: ?bool = null,
    escapeHatches: []const scorer.EscapeHatch = &.{},
    weakenedTests: []const scorer.WeakenedTest = &.{},
};

pub const FunctionMetrics = struct {
    path: []const u8,
    functions: []const scorer.RawFunction = &.{},
    astEmptyCatch: bool = false,
};

pub const AstOptions = struct {
    git_program: []const u8 = "git",
    skip_paths: []const []const u8 = &.{},
    batch_runner: ts_metrics.BatchRunner = .{},
};

pub const Request = struct {
    repo_root: []const u8,
    checkout_root: []const u8,
    base_sha: []const u8,
    head_sha: []const u8,
    diff: review_git.DiffDocument,
    config: signals_config.ReviewConfig,
    git_runner: review_git.GitRunner = .{},
    head_nav: ?*const nav_index.Snapshot = null,
    base_nav: ?*const nav_index.Snapshot = null,
    history: ?HistoryAnalysis = null,
    heuristics: []const FileHeuristic = &.{},
    function_metrics: []const FunctionMetrics = &.{},
    ast: ?AstOptions = null,
};

pub fn analyze(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) !signals_schema.ReviewSignals {
    std.debug.assert(request.repo_root.len > 0);
    std.debug.assert(request.checkout_root.len > 0);
    std.debug.assert(request.base_sha.len > 0);
    std.debug.assert(request.head_sha.len > 0);
    std.debug.assert(request.config.history.days > 0);
    std.debug.assert(request.config.history.max_commits > 0);

    const raw_files = try allocator.alloc(scorer.RawFile, request.diff.files.len);
    defer allocator.free(raw_files);
    for (request.diff.files, 0..) |file, index| {
        raw_files[index] = .{
            .path = diffPath(file),
            .additions = @intCast(@min(file.additions, std.math.maxInt(u32))),
            .deletions = @intCast(@min(file.deletions, std.math.maxInt(u32))),
        };
    }

    var history_available = false;
    var missing_co_changes: []const signals_schema.MissingCoChange = &.{};
    var churn_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer churn_index.deinit(allocator);
    if (request.history) |history| {
        history_available = history.available;
        missing_co_changes = history.missing_co_changes;
        try indexPaths(allocator, &churn_index, history.churn);
    }

    var heuristic_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer heuristic_index.deinit(allocator);
    try indexPaths(allocator, &heuristic_index, request.heuristics);

    var ast_files: []ts_metrics.FileFunctions = &.{};
    if (request.ast) |ast| {
        ast_files = try collectAstFunctionsAlloc(allocator, io, request, ast, heuristic_index);
    }
    defer ts_metrics.freeFileFunctions(allocator, ast_files);

    const metrics = try mergeFunctionMetricsAlloc(allocator, ast_files, request.function_metrics);
    defer allocator.free(metrics);
    var metrics_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer metrics_index.deinit(allocator);
    try indexPaths(allocator, &metrics_index, metrics);

    applyIndexes(raw_files, request, churn_index, heuristic_index, metrics, metrics_index);

    return scorer.scoreAndPromote(allocator, .{
        .files = raw_files,
        .missingCoChanges = missing_co_changes,
        .historyAvailable = history_available,
        .historyDays = request.config.history.days,
        .historyCommitCap = request.config.history.max_commits,
    }, request.config);
}

fn applyIndexes(
    raw_files: []scorer.RawFile,
    request: Request,
    churn_index: std.StringHashMapUnmanaged(u32),
    heuristic_index: std.StringHashMapUnmanaged(u32),
    metrics: []const FunctionMetrics,
    metrics_index: std.StringHashMapUnmanaged(u32),
) void {
    std.debug.assert(raw_files.len <= review_schema.max_records);
    std.debug.assert(raw_files.len <= std.math.maxInt(u32));
    for (raw_files) |*raw| {
        if (churn_index.get(raw.path)) |position| {
            const churn = request.history.?.churn[position];
            raw.churnTouches = churn.touches;
            raw.isHotspot = churn.isHotspot;
        }
        if (heuristic_index.get(raw.path)) |position| {
            const heuristic = request.heuristics[position];
            raw.noiseKind = heuristic.noiseKind;
            raw.highRiskPathCategory = heuristic.highRiskPathCategory;
            raw.hasMatchingTestChange = heuristic.hasMatchingTestChange;
            raw.escapeHatches = heuristic.escapeHatches;
            raw.weakenedTests = heuristic.weakenedTests;
        }
        if (metrics_index.get(raw.path)) |position| {
            std.debug.assert(position < metrics.len);
            raw.functions = metrics[position].functions;
            raw.astEmptyCatch = metrics[position].astEmptyCatch;
        }
    }
}

fn collectAstFunctionsAlloc(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
    ast: AstOptions,
    heuristic_index: std.StringHashMapUnmanaged(u32),
) ![]ts_metrics.FileFunctions {
    std.debug.assert(request.diff.files.len <= review_schema.max_records);
    std.debug.assert(ast.git_program.len > 0);
    var inputs: std.ArrayList(ts_metrics.FileInput) = .empty;
    defer inputs.deinit(allocator);
    try inputs.ensureTotalCapacity(allocator, @intCast(@min(request.diff.files.len, ts_metrics.max_batch_files)));
    for (request.diff.files) |file| {
        if (inputs.items.len >= ts_metrics.max_batch_files) break;
        if (file.newPath.len == 0) continue;
        if (file.status == .deleted) continue;
        if (ts_runtime.languageForPath(file.newPath) == null) continue;
        if (skipAstPath(request, ast, heuristic_index, file.newPath)) continue;
        inputs.appendAssumeCapacity(.{
            .path = file.newPath,
            .basePath = file.oldPath,
            .status = file.status,
        });
    }
    if (inputs.items.len == 0) return &.{};
    return ts_metrics.analyzeFilesAlloc(allocator, io, .{
        .repo_root = request.repo_root,
        .checkout_root = request.checkout_root,
        .base_sha = request.base_sha,
        .git_program = ast.git_program,
        .patch = request.diff.rawPatch,
        .files = inputs.items,
        .batch_runner = ast.batch_runner,
    });
}

fn skipAstPath(
    request: Request,
    ast: AstOptions,
    heuristic_index: std.StringHashMapUnmanaged(u32),
    path: []const u8,
) bool {
    std.debug.assert(path.len > 0);
    for (ast.skip_paths) |skipped| {
        if (std.mem.eql(u8, skipped, path)) return true;
    }
    if (heuristic_index.get(path)) |position| {
        if (request.heuristics[position].noiseKind != null) return true;
    }
    return false;
}

fn mergeFunctionMetricsAlloc(
    allocator: std.mem.Allocator,
    ast_files: []const ts_metrics.FileFunctions,
    explicit: []const FunctionMetrics,
) ![]FunctionMetrics {
    std.debug.assert(ast_files.len <= ts_metrics.max_batch_files);
    std.debug.assert(ast_files.len + explicit.len <= review_schema.max_records);
    const combined = try allocator.alloc(FunctionMetrics, ast_files.len + explicit.len);
    for (ast_files, 0..) |file, index| {
        std.debug.assert(file.path.len > 0);
        combined[index] = .{
            .path = file.path,
            .functions = file.functions,
            .astEmptyCatch = true,
        };
    }
    @memcpy(combined[ast_files.len..], explicit);
    return combined;
}

fn diffPath(file: review_git.DiffFileSummary) []const u8 {
    std.debug.assert(file.oldPath.len <= review_schema.max_string_bytes);
    std.debug.assert(file.newPath.len <= review_schema.max_string_bytes);
    if (file.newPath.len > 0) return file.newPath;
    return file.oldPath;
}

fn indexPaths(
    allocator: std.mem.Allocator,
    index: *std.StringHashMapUnmanaged(u32),
    entries: anytype,
) std.mem.Allocator.Error!void {
    std.debug.assert(entries.len <= review_schema.max_records);
    std.debug.assert(entries.len <= std.math.maxInt(u32));
    try index.ensureTotalCapacity(allocator, @intCast(entries.len));
    for (entries, 0..) |entry, position| {
        std.debug.assert(entry.path.len > 0);
        index.putAssumeCapacity(entry.path, @intCast(position));
    }
}
