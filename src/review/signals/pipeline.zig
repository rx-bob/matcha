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
const ts_metrics = @import("ts_metrics.zig");
const ts_runtime = @import("ts_runtime.zig");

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
    git_program: []const u8 = "git",
    git_runner: ?review_git.GitRunner = null,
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

    var ast_files: []ts_metrics.FileFunctions = &.{};
    if (request.ast) |ast| {
        ast_files = try collectAstFunctionsAlloc(allocator, io, request, ast, heuristics, heuristic_index);
    }
    defer ts_metrics.freeFileFunctions(allocator, ast_files);

    const metrics = try mergeFunctionMetricsAlloc(allocator, ast_files, request.function_metrics);
    defer allocator.free(metrics);
    var metrics_index: std.StringHashMapUnmanaged(u32) = .empty;
    defer metrics_index.deinit(allocator);
    try indexPaths(allocator, &metrics_index, metrics);

    var computed_fan_in: ?scip_fanin.Result = null;
    defer if (computed_fan_in) |*result| result.deinit(allocator);
    if (has_nav) {
        const function_deltas = try functionDeltasAlloc(allocator, metrics);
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
        history,
        heuristics,
        churn_index,
        heuristic_index,
        metrics,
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
    history: HistoryAnalysis,
    heuristics: []const FileHeuristic,
    churn_index: std.StringHashMapUnmanaged(u32),
    heuristic_index: std.StringHashMapUnmanaged(u32),
    metrics: []const FunctionMetrics,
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
    heuristics: []const FileHeuristic,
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
        if (skipAstPath(ast, heuristics, heuristic_index, file.newPath)) continue;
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
    ast: AstOptions,
    heuristics: []const FileHeuristic,
    heuristic_index: std.StringHashMapUnmanaged(u32),
    path: []const u8,
) bool {
    std.debug.assert(path.len > 0);
    for (ast.skip_paths) |skipped| {
        if (std.mem.eql(u8, skipped, path)) return true;
    }
    if (heuristic_index.get(path)) |position| {
        std.debug.assert(position < heuristics.len);
        if (heuristics[position].noiseKind != null) return true;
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
    std.debug.assert(entries.len <= std.math.maxInt(u32));
    try index.ensureTotalCapacity(allocator, @intCast(entries.len));
    for (entries, 0..) |entry, position| {
        std.debug.assert(entry.path.len > 0);
        index.putAssumeCapacity(entry.path, @intCast(position));
    }
}

pub const max_prompt_brief_bytes: usize = 4096;
pub const brief_max_high_files: usize = 8;
pub const brief_max_medium_files: usize = 4;
pub const brief_max_low_files: usize = 3;
pub const brief_max_reasons: usize = 4;
pub const brief_max_reason_bytes: usize = 88;
pub const brief_max_field_bytes: usize = 128;
pub const brief_max_functions: usize = 8;
pub const brief_max_co_changes: usize = 4;
pub const brief_max_symbols: usize = 4;
pub const brief_max_items: usize = 12;
pub const brief_max_line_bytes: usize = 640;

pub fn formatPromptBriefAlloc(
    allocator: std.mem.Allocator,
    signals: *const signals_schema.ReviewSignals,
    max_bytes: usize,
) std.mem.Allocator.Error![]u8 {
    std.debug.assert(signals.files.len <= review_schema.max_records);
    std.debug.assert(signals.items.len <= review_schema.max_records);
    var builder: BriefBuilder = .{ .allocator = allocator, .limit = max_bytes };
    errdefer builder.deinit();
    builder.print(
        "Signals: {d} high, {d} medium, {d} low, {d} noise, {d} promoted.",
        .{
            signals.summary.highRiskFiles,
            signals.summary.mediumRiskFiles,
            signals.summary.lowRiskFiles,
            signals.summary.noiseFiles,
            signals.items.len,
        },
    );
    try builder.commit();
    try writeBriefFiles(&builder, signals.files, .high, brief_max_high_files, "High-risk files:");
    try writeBriefItems(&builder, signals.items);
    try writeBriefFiles(
        &builder,
        signals.files,
        .medium,
        brief_max_medium_files,
        "Medium-risk files:",
    );
    try writeBriefFunctions(&builder, signals.files);
    try writeBriefCoChanges(&builder, signals.summary.missingCoChanges);
    try writeBriefSymbols(&builder, signals.files);
    try writeBriefFiles(&builder, signals.files, .low, brief_max_low_files, "Low-risk files:");
    return builder.output.toOwnedSlice(allocator);
}

const BriefRank = struct {
    tier: signals_schema.RiskTier,
    score: u32,
    fan_in: u32,
    file: usize,
    entry: usize,

    fn before(left: BriefRank, right: BriefRank) bool {
        std.debug.assert(left.file <= right.file or right.file <= left.file);
        const left_tier: u8 = @backingInt(left.tier);
        const right_tier: u8 = @backingInt(right.tier);
        if (left_tier != right_tier) return left_tier < right_tier;
        if (left.score != right.score) return left.score > right.score;
        if (left.fan_in != right.fan_in) return left.fan_in > right.fan_in;
        if (left.file != right.file) return left.file < right.file;
        return left.entry < right.entry;
    }
};

fn insertRanked(picks: []BriefRank, count: *usize, candidate: BriefRank) void {
    std.debug.assert(picks.len > 0);
    std.debug.assert(count.* <= picks.len);
    if (count.* == picks.len and !BriefRank.before(candidate, picks[count.* - 1])) return;
    var position = if (count.* < picks.len) count.* else picks.len - 1;
    while (position > 0 and BriefRank.before(candidate, picks[position - 1])) : (position -= 1) {
        picks[position] = picks[position - 1];
    }
    picks[position] = candidate;
    if (count.* < picks.len) count.* += 1;
}

const BriefLine = struct {
    buffer: [brief_max_line_bytes]u8 = undefined,
    len: usize = 0,
    overflow: bool = false,

    fn print(self: *BriefLine, comptime format: []const u8, args: anytype) void {
        std.debug.assert(self.len <= self.buffer.len);
        if (self.overflow) return;
        const appended = std.fmt.bufPrint(self.buffer[self.len..], format, args) catch {
            self.overflow = true;
            return;
        };
        self.len += appended.len;
    }

    fn append(self: *BriefLine, text: []const u8) void {
        std.debug.assert(self.len <= self.buffer.len);
        if (self.overflow) return;
        if (self.len + text.len > self.buffer.len) {
            self.overflow = true;
            return;
        }
        @memcpy(self.buffer[self.len..][0..text.len], text);
        self.len += text.len;
    }

    fn written(self: *const BriefLine) []const u8 {
        std.debug.assert(self.len <= self.buffer.len);
        return self.buffer[0..self.len];
    }
};

const BriefBuilder = struct {
    allocator: std.mem.Allocator,
    output: std.ArrayList(u8) = .empty,
    limit: usize,
    full: bool = false,
    line: BriefLine = .{},
    pending_header: ?[]const u8 = null,

    fn deinit(self: *BriefBuilder) void {
        self.output.deinit(self.allocator);
    }

    fn reset(self: *BriefBuilder) void {
        self.line = .{};
    }

    fn beginSection(self: *BriefBuilder, header: []const u8) void {
        std.debug.assert(header.len > 0);
        self.pending_header = header;
    }

    fn print(self: *BriefBuilder, comptime format: []const u8, args: anytype) void {
        if (self.full) return;
        self.line.print(format, args);
    }

    fn append(self: *BriefBuilder, text: []const u8) void {
        if (self.full) return;
        self.line.append(text);
    }

    fn appendField(self: *BriefBuilder, text: []const u8) void {
        var buffer: [brief_max_field_bytes]u8 = undefined;
        self.append(sanitizePromptField(&buffer, text));
    }

    fn appendReason(self: *BriefBuilder, text: []const u8) void {
        var buffer: [brief_max_reason_bytes]u8 = undefined;
        self.append(sanitizePromptField(&buffer, text));
    }

    fn commit(self: *BriefBuilder) std.mem.Allocator.Error!void {
        if (self.full) return;
        if (self.line.overflow) {
            self.reset();
            return;
        }
        const text = self.line.written();
        if (text.len == 0) return;
        const header_bytes = if (self.pending_header) |header| header.len + 1 else 0;
        if (self.output.items.len + header_bytes + text.len + 1 > self.limit) {
            self.full = true;
            self.reset();
            self.pending_header = null;
            return;
        }
        if (self.pending_header) |header| {
            try self.output.appendSlice(self.allocator, header);
            try self.output.append(self.allocator, '\n');
        }
        try self.output.appendSlice(self.allocator, text);
        try self.output.append(self.allocator, '\n');
        self.pending_header = null;
        self.reset();
    }
};

fn writeBriefFiles(
    builder: *BriefBuilder,
    files: []const signals_schema.FileSignals,
    tier: signals_schema.RiskTier,
    max_files: usize,
    header: []const u8,
) std.mem.Allocator.Error!void {
    std.debug.assert(files.len <= review_schema.max_records);
    std.debug.assert(max_files > 0);
    std.debug.assert(max_files <= brief_max_high_files);
    std.debug.assert(header.len > 0);
    var picks: [brief_max_high_files]BriefRank = undefined;
    var count: usize = 0;
    for (files, 0..) |file, index| {
        if (file.riskTier != tier) continue;
        insertRanked(picks[0..max_files], &count, .{
            .tier = tier,
            .score = file.riskScore,
            .fan_in = 0,
            .file = index,
            .entry = 0,
        });
    }
    if (count == 0) return;
    builder.beginSection(header);
    for (picks[0..count]) |pick| {
        const file = files[pick.file];
        const reason_count = @min(file.riskReasons.len, brief_max_reasons);
        builder.append("- ");
        builder.appendField(file.path);
        builder.print(" (score {d})", .{file.riskScore});
        for (file.riskReasons[0..reason_count], 0..) |reason, position| {
            builder.append(if (position == 0) ": " else "; ");
            builder.appendReason(reason);
        }
        try builder.commit();
    }
}

fn writeBriefItems(
    builder: *BriefBuilder,
    items: []const signals_schema.SignalItem,
) std.mem.Allocator.Error!void {
    std.debug.assert(items.len <= review_schema.max_records);
    if (items.len == 0) return;
    builder.beginSection("Already flagged deterministic items (do not restate):");
    for (items[0..@min(items.len, brief_max_items)]) |item| {
        builder.print("- [{s}] ", .{@tagName(item.severity)});
        builder.appendField(item.title);
        builder.print(" ({s})", .{@tagName(item.category)});
        if (item.anchor) |anchor| {
            builder.append(" ");
            builder.appendField(anchor.file);
            builder.print(":{d}", .{anchor.startLine});
        }
        try builder.commit();
    }
}

fn writeBriefFunctions(
    builder: *BriefBuilder,
    files: []const signals_schema.FileSignals,
) std.mem.Allocator.Error!void {
    std.debug.assert(files.len <= review_schema.max_records);
    var picks: [brief_max_functions]BriefRank = undefined;
    var count: usize = 0;
    for (files, 0..) |file, file_index| {
        if (file.riskTier == .noise) continue;
        for (file.functions, 0..) |function, function_index| {
            if (!notableFunction(function)) continue;
            insertRanked(picks[0..], &count, .{
                .tier = file.riskTier,
                .score = file.riskScore,
                .fan_in = 0,
                .file = file_index,
                .entry = function_index,
            });
        }
    }
    if (count == 0) return;
    builder.beginSection("Function deltas:");
    for (picks[0..count]) |pick| {
        const file = files[pick.file];
        const function = file.functions[pick.entry];
        builder.append("- ");
        builder.appendField(file.path);
        builder.append("::");
        builder.appendField(function.name);
        builder.print(" L{d}-{d}:", .{ function.startLine, function.endLine });
        if (function.cyclomaticDelta != 0) {
            writeSignedDelta(builder, " CC ", function.cyclomaticDelta);
        }
        if (function.maxNestingDelta != 0) {
            writeSignedDelta(builder, ", nesting ", function.maxNestingDelta);
        }
        if (function.lineCountDelta != 0) {
            writeSignedDelta(builder, ", lines ", function.lineCountDelta);
        }
        if (function.signatureChanged) builder.append(", signature changed");
        if (function.emptyCatchAdded > 0) {
            builder.print(", empty catch +{d}", .{function.emptyCatchAdded});
        }
        try builder.commit();
    }
}

fn notableFunction(function: signals_schema.FunctionDelta) bool {
    std.debug.assert(function.name.len > 0);
    return function.cyclomaticDelta > 0 or
        function.maxNestingDelta > 0 or
        function.signatureChanged or
        function.emptyCatchAdded > 0;
}

fn writeSignedDelta(builder: *BriefBuilder, label: []const u8, value: i32) void {
    std.debug.assert(value != 0);
    builder.append(label);
    builder.print("{s}{d}", .{ if (value > 0) "+" else "-", @abs(value) });
}

fn writeBriefCoChanges(
    builder: *BriefBuilder,
    co_changes: []const signals_schema.MissingCoChange,
) std.mem.Allocator.Error!void {
    std.debug.assert(co_changes.len <= review_schema.max_records);
    if (co_changes.len == 0) return;
    builder.beginSection("Missing co-changes:");
    for (co_changes[0..@min(co_changes.len, brief_max_co_changes)]) |co_change| {
        builder.append("- ");
        builder.appendField(co_change.changedPath);
        builder.append(" -> ");
        builder.appendField(co_change.expectedPath);
        builder.print(" ({d}%, {d}/{d})", .{
            co_change.confidencePct,
            co_change.coChangeCount,
            co_change.totalTouches,
        });
        try builder.commit();
    }
}

fn writeBriefSymbols(
    builder: *BriefBuilder,
    files: []const signals_schema.FileSignals,
) std.mem.Allocator.Error!void {
    std.debug.assert(files.len <= review_schema.max_records);
    var picks: [brief_max_symbols]BriefRank = undefined;
    var count: usize = 0;
    for (files, 0..) |file, file_index| {
        if (file.riskTier == .noise) continue;
        for (file.changedSymbols, 0..) |symbol, symbol_index| {
            insertRanked(picks[0..], &count, .{
                .tier = file.riskTier,
                .score = file.riskScore,
                .fan_in = symbol.callerFiles,
                .file = file_index,
                .entry = symbol_index,
            });
        }
    }
    if (count == 0) return;
    builder.beginSection("High fan-in symbols:");
    for (picks[0..count]) |pick| {
        const symbol = files[pick.file].changedSymbols[pick.entry];
        builder.append("- ");
        builder.appendField(symbol.symbolName);
        builder.append(" (");
        builder.appendField(symbol.file);
        builder.print(":{d}): {d} callers", .{ symbol.line, symbol.callerFiles });
        try builder.commit();
    }
}

pub fn sanitizePromptField(buffer: []u8, text: []const u8) []const u8 {
    std.debug.assert(buffer.len > 0);
    var len: usize = 0;
    var pending_space = false;
    for (text) |byte| {
        if (byte < 0x20 or byte == 0x7F or byte == ' ') {
            if (len > 0) pending_space = true;
            continue;
        }
        if (pending_space) {
            if (len == buffer.len) break;
            buffer[len] = ' ';
            len += 1;
            pending_space = false;
        }
        if (len == buffer.len) break;
        buffer[len] = byte;
        len += 1;
    }
    return briefTrimUtf8End(buffer[0..len]);
}

fn briefTrimUtf8End(text: []const u8) []const u8 {
    var start = text.len;
    while (start > 0 and (text[start - 1] & 0xC0) == 0x80) : (start -= 1) {}
    if (start == 0) return text;
    const lead = text[start - 1];
    const expected: usize = if (lead < 0x80)
        1
    else if (lead < 0xE0)
        2
    else if (lead < 0xF0)
        3
    else if (lead < 0xF8)
        4
    else
        1;
    if (text.len - (start - 1) < expected) return text[0 .. start - 1];
    return text;
}
