const std = @import("std");
const nav_index = @import("../../nav/nav_index.zig");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const diff_heuristics = @import("diff_heuristics.zig");
const signals_config = @import("config.zig");
const signals_schema = @import("schema.zig");
const scorer = @import("scorer.zig");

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

pub const FileHeuristic = diff_heuristics.FileAnalysis;

pub const FunctionMetrics = struct {
    path: []const u8,
    functions: []const scorer.RawFunction = &.{},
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
};

pub fn analyze(
    allocator: std.mem.Allocator,
    io: std.Io,
    request: Request,
) !signals_schema.ReviewSignals {
    _ = io;
    std.debug.assert(request.repo_root.len > 0);
    std.debug.assert(request.checkout_root.len > 0);
    std.debug.assert(request.base_sha.len > 0);
    std.debug.assert(request.head_sha.len > 0);
    std.debug.assert(request.config.history.days > 0);
    std.debug.assert(request.config.history.max_commits > 0);
    if (request.diff.files.len > review_schema.max_records) return error.InvalidDocument;
    if (request.heuristics.len > review_schema.max_records) return error.InvalidDocument;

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

    var computed_heuristics: ?diff_heuristics.HeuristicsResult = null;
    defer if (computed_heuristics) |*result| result.deinit(allocator);
    const heuristics: []const FileHeuristic = if (request.heuristics.len > 0)
        request.heuristics
    else blk: {
        computed_heuristics = try diff_heuristics.analyze(allocator, request.diff);
        break :blk computed_heuristics.?.files;
    };

    var heuristic_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer heuristic_index.deinit(allocator);
    try indexPaths(allocator, &heuristic_index, heuristics);

    var metrics_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer metrics_index.deinit(allocator);
    try indexPaths(allocator, &metrics_index, request.function_metrics);

    applyIndexes(raw_files, request, heuristics, churn_index, heuristic_index, metrics_index);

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
    heuristics: []const FileHeuristic,
    churn_index: std.StringHashMapUnmanaged(u32),
    heuristic_index: std.StringHashMapUnmanaged(u32),
    metrics_index: std.StringHashMapUnmanaged(u32),
) void {
    std.debug.assert(raw_files.len <= std.math.maxInt(u32));
    std.debug.assert(heuristics.len <= std.math.maxInt(u32));
    for (raw_files) |*raw| {
        if (churn_index.get(raw.path)) |position| {
            const churn = request.history.?.churn[position];
            raw.churnTouches = churn.touches;
            raw.isHotspot = churn.isHotspot;
        }
        if (heuristic_index.get(raw.path)) |position| {
            const heuristic = heuristics[position];
            raw.noiseKind = heuristic.noiseKind;
            raw.highRiskPathCategory = heuristic.highRiskPathCategory;
            raw.hasMatchingTestChange = heuristic.hasMatchingTestChange;
            raw.escapeHatches = heuristic.escapeHatches;
            raw.weakenedTests = heuristic.weakenedTests;
        }
        if (metrics_index.get(raw.path)) |position| {
            raw.functions = request.function_metrics[position].functions;
        }
    }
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
    std.debug.assert(entries.len <= std.math.maxInt(u32));
    try index.ensureTotalCapacity(allocator, @intCast(entries.len));
    for (entries, 0..) |entry, position| {
        std.debug.assert(entry.path.len > 0);
        index.putAssumeCapacity(entry.path, @intCast(position));
    }
}
