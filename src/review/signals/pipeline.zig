const std = @import("std");
const nav_index = @import("../../nav/nav_index.zig");
const review_git = @import("../review_git.zig");
const review_schema = @import("../review_schema.zig");
const diff_heuristics = @import("diff_heuristics.zig");
const git_history = @import("git_history.zig");
const signals_config = @import("config.zig");
const signals_schema = @import("schema.zig");
const scip_fanin = @import("scip_fanin.zig");
const scorer = @import("scorer.zig");

pub const ChurnEntry = git_history.ChurnEntry;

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
    git_program: []const u8 = "git",
    git_runner: ?review_git.GitRunner = null,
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
    std.debug.assert(request.repo_root.len > 0);
    std.debug.assert(request.checkout_root.len > 0);
    std.debug.assert(request.base_sha.len > 0);
    std.debug.assert(request.head_sha.len > 0);
    std.debug.assert(request.config.history.days > 0);
    std.debug.assert(request.config.history.max_commits > 0);
    std.debug.assert(request.git_program.len > 0);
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

    var computed_heuristics: ?diff_heuristics.PatchAnalysis = null;
    defer if (computed_heuristics) |*result| result.deinit(allocator);
    var owned_hunk_ranges: ?[]const diff_heuristics.HunkRange = null;
    defer if (owned_hunk_ranges) |ranges| {
        if (ranges.len > 0) allocator.free(ranges);
    };
    var hunk_ranges: []const diff_heuristics.HunkRange = &.{};
    const has_nav = request.head_nav != null or request.base_nav != null;
    const heuristics: []const FileHeuristic = if (request.heuristics.len > 0) blk: {
        if (has_nav) {
            owned_hunk_ranges = try diff_heuristics.hunkRangesAlloc(allocator, request.diff);
            hunk_ranges = owned_hunk_ranges.?;
        }
        break :blk request.heuristics;
    } else blk: {
        computed_heuristics = try diff_heuristics.analyzePatch(allocator, request.diff);
        hunk_ranges = computed_heuristics.?.hunk_ranges;
        break :blk computed_heuristics.?.files;
    };

    var computed_history: ?git_history.Result = null;
    defer if (computed_history) |*result| result.deinit(allocator);
    var owned_paths: ?[]const []const u8 = null;
    defer if (owned_paths) |paths| allocator.free(paths);
    const history: HistoryAnalysis = if (request.history) |supplied|
        supplied
    else blk: {
        owned_paths = try changedPathsAlloc(allocator, request.diff);
        computed_history = try git_history.analyze(allocator, io, .{
            .repo_root = request.repo_root,
            .base_sha = request.base_sha,
            .changed_paths = owned_paths.?,
            .config = request.config,
            .git_program = request.git_program,
            .git_runner = request.git_runner orelse git_history.default_runner,
        });
        break :blk .{
            .available = computed_history.?.history_available,
            .churn = computed_history.?.churn,
            .missing_co_changes = computed_history.?.missing_co_changes,
        };
    };

    var churn_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer churn_index.deinit(allocator);
    try indexPaths(allocator, &churn_index, history.churn);

    var heuristic_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer heuristic_index.deinit(allocator);
    try indexPaths(allocator, &heuristic_index, heuristics);

    var metrics_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer metrics_index.deinit(allocator);
    try indexPaths(allocator, &metrics_index, request.function_metrics);

    var computed_fan_in: ?scip_fanin.Result = null;
    defer if (computed_fan_in) |*result| result.deinit(allocator);
    if (has_nav) {
        const function_deltas = try functionDeltasAlloc(allocator, request.function_metrics);
        defer if (function_deltas.len > 0) allocator.free(function_deltas);
        computed_fan_in = try scip_fanin.analyze(
            allocator,
            request.head_nav,
            request.base_nav,
            request.diff.files,
            hunk_ranges,
            function_deltas,
        );
    }

    var fan_in_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer fan_in_index.deinit(allocator);
    if (computed_fan_in) |result| try indexPaths(allocator, &fan_in_index, result.files);

    applyIndexes(
        raw_files,
        request,
        history,
        heuristics,
        churn_index,
        heuristic_index,
        metrics_index,
    );
    applyFanIn(raw_files, computed_fan_in, fan_in_index);

    return scorer.scoreAndPromote(allocator, .{
        .files = raw_files,
        .missingCoChanges = history.missing_co_changes,
        .historyAvailable = history.available,
        .historyDays = request.config.history.days,
        .historyCommitCap = request.config.history.max_commits,
    }, request.config);
}

fn changedPathsAlloc(
    allocator: std.mem.Allocator,
    document: review_git.DiffDocument,
) std.mem.Allocator.Error![]const []const u8 {
    std.debug.assert(document.files.len <= review_schema.max_records);
    const paths = try allocator.alloc([]const u8, document.files.len);
    for (document.files, paths) |file, *path| {
        path.* = diffPath(file);
    }
    return paths;
}

fn applyFanIn(
    raw_files: []scorer.RawFile,
    computed_fan_in: ?scip_fanin.Result,
    fan_in_index: std.StringHashMapUnmanaged(u32),
) void {
    std.debug.assert(raw_files.len <= std.math.maxInt(u32));
    const result = computed_fan_in orelse return;
    std.debug.assert(fan_in_index.count() <= result.files.len);
    for (raw_files) |*raw| {
        const position = fan_in_index.get(raw.path) orelse continue;
        const fan_in = result.files[position];
        raw.maxFanIn = fan_in.maxFanIn;
        raw.changedSymbols = fan_in.changedSymbols;
    }
}

fn functionDeltasAlloc(
    allocator: std.mem.Allocator,
    metrics: []const FunctionMetrics,
) std.mem.Allocator.Error![]const scip_fanin.FunctionDelta {
    std.debug.assert(metrics.len <= review_schema.max_records);
    var total: usize = 0;
    for (metrics) |entry| {
        if (entry.functions.len > review_schema.max_records - total) {
            total = review_schema.max_records;
            break;
        }
        total += entry.functions.len;
    }
    if (total == 0) return &.{};
    const deltas = try allocator.alloc(scip_fanin.FunctionDelta, total);
    var filled: usize = 0;
    outer: for (metrics) |entry| {
        for (entry.functions) |function| {
            if (filled == deltas.len) break :outer;
            deltas[filled] = .{
                .path = entry.path,
                .startLine = function.startLine,
                .endLine = function.endLine,
                .signatureChanged = function.signatureChanged,
            };
            filled += 1;
        }
    }
    std.debug.assert(filled == deltas.len);
    return deltas;
}

fn applyIndexes(
    raw_files: []scorer.RawFile,
    request: Request,
    history: HistoryAnalysis,
    heuristics: []const FileHeuristic,
    churn_index: std.StringHashMapUnmanaged(u32),
    heuristic_index: std.StringHashMapUnmanaged(u32),
    metrics_index: std.StringHashMapUnmanaged(u32),
) void {
    std.debug.assert(raw_files.len <= std.math.maxInt(u32));
    std.debug.assert(heuristics.len <= std.math.maxInt(u32));
    std.debug.assert(churn_index.count() <= history.churn.len);
    for (raw_files) |*raw| {
        if (churn_index.get(raw.path)) |position| {
            const churn = history.churn[position];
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
