const std = @import("std");
const review_schema = @import("../review_schema.zig");
const signals_config = @import("config.zig");
const signals_schema = @import("schema.zig");

pub const high_risk_score: u32 = 60;
pub const medium_risk_score: u32 = 25;

pub const weight_cyclomatic_point: u32 = 1;
pub const weight_nesting_level: u32 = 4;
pub const weight_public_api_change: u32 = 20;
pub const weight_hotspot: u32 = 15;
pub const weight_high_risk_path: u32 = 20;
pub const weight_missing_co_change: u32 = 10;
pub const weight_test_gap: u32 = 8;
pub const weight_weakened_test: u32 = 25;
pub const weight_escape_hatch: u32 = 4;
pub const weight_caller_file: u32 = 2;

pub const max_kind_bytes: usize = 256;

pub const ast_empty_catch_kinds = [_][]const u8{
    "empty_catch",
    "empty-catch",
    "emptycatch",
    "empty catch",
    "swallowed_error",
};

pub fn isAstEmptyCatchKind(kind: []const u8) bool {
    std.debug.assert(kind.len <= max_kind_bytes);
    for (ast_empty_catch_kinds) |candidate| {
        if (std.mem.eql(u8, candidate, kind)) return true;
    }
    return false;
}

pub const RawFunction = struct {
    name: []const u8,
    startLine: u32,
    endLine: u32,
    cyclomaticBefore: u32 = 0,
    cyclomaticAfter: u32 = 0,
    maxNestingBefore: u32 = 0,
    maxNestingAfter: u32 = 0,
    lineCountBefore: u32 = 0,
    lineCountAfter: u32 = 0,
    paramCountBefore: u32 = 0,
    paramCountAfter: u32 = 0,
    signatureChanged: bool = false,
    isPublic: bool = false,
    isPublicBefore: bool = false,
    emptyCatchAdded: u32 = 0,
    emptyCatchLine: u32 = 0,
};

pub const EscapeHatch = struct {
    line: u32,
    kind: []const u8,
};

pub const WeakenedTest = struct {
    line: u32,
    kind: []const u8,
    reason: []const u8,
};

pub const RawFile = struct {
    path: []const u8,
    additions: u32 = 0,
    deletions: u32 = 0,
    noiseKind: ?signals_schema.NoiseKind = null,
    churnTouches: ?u32 = null,
    isHotspot: ?bool = null,
    highRiskPathCategory: ?signals_schema.HighRiskPathKind = null,
    hasMatchingTestChange: ?bool = null,
    escapeHatches: []const EscapeHatch = &.{},
    weakenedTests: []const WeakenedTest = &.{},
    astEmptyCatch: bool = false,
    maxFanIn: ?u32 = null,
    changedSymbols: []const signals_schema.FanInSymbol = &.{},
    functions: []const RawFunction = &.{},
};

pub const RawInputs = struct {
    files: []const RawFile = &.{},
    missingCoChanges: []const signals_schema.MissingCoChange = &.{},
    historyAvailable: bool = false,
    historyDays: u32 = 1,
    historyCommitCap: u32 = 1,
};

pub fn scoreAndPromote(
    allocator: std.mem.Allocator,
    raw_inputs: RawInputs,
    config: signals_config.ReviewConfig,
) !signals_schema.ReviewSignals {
    std.debug.assert(config.history.days > 0);
    std.debug.assert(config.history.max_commits > 0);
    std.debug.assert(config.thresholds.co_change_min_confidence_pct <= 100);
    std.debug.assert(raw_inputs.historyDays > 0);
    std.debug.assert(raw_inputs.historyCommitCap > 0);

    const co_changes = try filterCoChangesAlloc(
        allocator,
        raw_inputs.files,
        raw_inputs.missingCoChanges,
        config.thresholds,
    );
    errdefer allocator.free(co_changes);
    errdefer freeCoChangesAlloc(allocator, co_changes);

    var summary: signals_schema.SignalsSummary = .{
        .highRiskFiles = 0,
        .mediumRiskFiles = 0,
        .lowRiskFiles = 0,
        .noiseFiles = 0,
        .complexitySpikes = 0,
        .missingCoChanges = co_changes,
        .untestedFiles = 0,
        .weakenedTests = 0,
        .escapeHatches = 0,
        .highRiskPaths = 0,
        .historyAvailable = raw_inputs.historyAvailable,
        .historyDays = raw_inputs.historyDays,
        .historyCommitCap = raw_inputs.historyCommitCap,
    };

    var files: std.ArrayList(signals_schema.FileSignals) = .empty;
    errdefer files.deinit(allocator);
    errdefer freeFileSignalsAlloc(allocator, files.items);
    var items: std.ArrayList(signals_schema.SignalItem) = .empty;
    errdefer items.deinit(allocator);
    errdefer freeSignalItemsAlloc(allocator, items.items);
    try files.ensureTotalCapacity(allocator, @intCast(raw_inputs.files.len));

    for (raw_inputs.files) |raw| {
        const scored = try scoreFile(allocator, raw, co_changes, config, &items, &summary);
        files.appendAssumeCapacity(scored);
    }

    summary.complexitySpikes = countCategory(items.items, .complexity);
    std.mem.sort(signals_schema.SignalItem, items.items, {}, itemLessThan);
    ensureUniqueItems(items.items);

    const owned_files = try files.toOwnedSlice(allocator);
    errdefer allocator.free(owned_files);
    errdefer freeFileSignalsAlloc(allocator, owned_files);
    const owned_items = try items.toOwnedSlice(allocator);
    return .{ .summary = summary, .files = owned_files, .items = owned_items };
}

fn freeFileSignalsAlloc(
    allocator: std.mem.Allocator,
    files: []const signals_schema.FileSignals,
) void {
    std.debug.assert(files.len <= review_schema.max_records);
    for (files) |file| freeFileSignals(allocator, file);
}

fn freeFunctionDeltas(
    allocator: std.mem.Allocator,
    deltas: []const signals_schema.FunctionDelta,
) void {
    std.debug.assert(deltas.len <= review_schema.max_records);
    for (deltas) |delta| allocator.free(delta.name);
    if (deltas.len > 0) allocator.free(deltas);
}

fn freeFileSignals(allocator: std.mem.Allocator, file: signals_schema.FileSignals) void {
    std.debug.assert(file.path.len > 0);
    std.debug.assert(file.riskReasons.len <= review_schema.max_records);
    for (file.riskReasons) |reason| allocator.free(reason);
    if (file.riskReasons.len > 0) allocator.free(file.riskReasons);
    freeFunctionDeltas(allocator, file.functions);
    if (file.changedSymbols.len > 0) allocator.free(file.changedSymbols);
}

fn freeSignalItemsAlloc(
    allocator: std.mem.Allocator,
    items: []const signals_schema.SignalItem,
) void {
    std.debug.assert(items.len <= review_schema.max_records);
    for (items) |item| freeSignalItem(allocator, item);
}

fn freeSignalItem(allocator: std.mem.Allocator, item: signals_schema.SignalItem) void {
    std.debug.assert(item.id.len > 0);
    std.debug.assert(item.title.len > 0);
    allocator.free(item.id);
    allocator.free(item.title);
    allocator.free(item.reason);
    if (item.relatedPaths.len > 0) allocator.free(item.relatedPaths);
}

fn filterCoChangesAlloc(
    allocator: std.mem.Allocator,
    files: []const RawFile,
    missing_co_changes: []const signals_schema.MissingCoChange,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error![]const signals_schema.MissingCoChange {
    std.debug.assert(files.len <= review_schema.max_records);
    std.debug.assert(missing_co_changes.len <= review_schema.max_records);
    var filtered: std.ArrayList(signals_schema.MissingCoChange) = .empty;
    errdefer filtered.deinit(allocator);
    errdefer freeCoChangesAlloc(allocator, filtered.items);
    for (missing_co_changes) |co_change| {
        std.debug.assert(co_change.changedPath.len > 0);
        std.debug.assert(co_change.expectedPath.len > 0);
        if (co_change.confidencePct < thresholds.co_change_min_confidence_pct) continue;
        if (co_change.coChangeCount < thresholds.co_change_min_commits) continue;
        if (!pathInFiles(files, co_change.changedPath)) continue;
        if (duplicateCoChange(filtered.items, co_change)) continue;
        const changed_path = try allocator.dupe(u8, co_change.changedPath);
        errdefer allocator.free(changed_path);
        const expected_path = try allocator.dupe(u8, co_change.expectedPath);
        errdefer allocator.free(expected_path);
        try filtered.append(allocator, .{
            .changedPath = changed_path,
            .expectedPath = expected_path,
            .confidencePct = co_change.confidencePct,
            .coChangeCount = co_change.coChangeCount,
            .totalTouches = co_change.totalTouches,
        });
    }
    return filtered.toOwnedSlice(allocator);
}

fn freeCoChangesAlloc(
    allocator: std.mem.Allocator,
    co_changes: []const signals_schema.MissingCoChange,
) void {
    std.debug.assert(co_changes.len <= review_schema.max_records);
    for (co_changes) |co_change| {
        allocator.free(co_change.changedPath);
        allocator.free(co_change.expectedPath);
    }
}

fn duplicateCoChange(
    existing: []const signals_schema.MissingCoChange,
    candidate: signals_schema.MissingCoChange,
) bool {
    std.debug.assert(candidate.changedPath.len > 0);
    std.debug.assert(candidate.expectedPath.len > 0);
    for (existing) |prior| {
        if (!std.mem.eql(u8, prior.changedPath, candidate.changedPath)) continue;
        if (std.mem.eql(u8, prior.expectedPath, candidate.expectedPath)) return true;
    }
    return false;
}

fn pathInFiles(files: []const RawFile, path: []const u8) bool {
    std.debug.assert(path.len > 0);
    std.debug.assert(files.len <= review_schema.max_records);
    for (files) |file| {
        if (std.mem.eql(u8, file.path, path)) return true;
    }
    return false;
}

fn ensureUniqueItems(items: []const signals_schema.SignalItem) void {
    std.debug.assert(items.len <= review_schema.max_records);
    for (items, 0..) |item, index| {
        std.debug.assert(item.id.len > 0);
        for (items[0..index]) |prior| {
            std.debug.assert(!std.mem.eql(u8, prior.id, item.id));
        }
    }
}

fn duplicateItemId(items: []const signals_schema.SignalItem, id: []const u8) bool {
    std.debug.assert(items.len <= review_schema.max_records);
    std.debug.assert(id.len > 0);
    for (items) |item| {
        if (item.id.len != id.len) continue;
        if (std.mem.eql(u8, item.id, id)) return true;
    }
    return false;
}

fn dedupeSymbolsAlloc(
    allocator: std.mem.Allocator,
    symbols: []const signals_schema.FanInSymbol,
) std.mem.Allocator.Error![]const signals_schema.FanInSymbol {
    std.debug.assert(symbols.len <= review_schema.max_records);
    var unique: std.ArrayList(signals_schema.FanInSymbol) = .empty;
    errdefer unique.deinit(allocator);
    try unique.ensureTotalCapacity(allocator, @intCast(symbols.len));
    for (symbols) |entry| {
        std.debug.assert(entry.symbol.line > 0);
        var duplicate = false;
        for (unique.items) |prior| {
            if (sameSymbol(prior.symbol, entry.symbol)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) unique.appendAssumeCapacity(entry);
    }
    return unique.toOwnedSlice(allocator);
}

fn convertChangedSymbolsAlloc(
    allocator: std.mem.Allocator,
    symbols: []const signals_schema.FanInSymbol,
) std.mem.Allocator.Error![]const signals_schema.SymbolFanIn {
    std.debug.assert(symbols.len <= review_schema.max_records);
    if (symbols.len == 0) return &.{};
    const converted = try allocator.alloc(signals_schema.SymbolFanIn, symbols.len);
    for (symbols, converted) |entry, *symbol| {
        std.debug.assert(entry.symbol.line > 0);
        symbol.* = entry.symbol;
    }
    return converted;
}

fn sameSymbol(left: signals_schema.SymbolFanIn, right: signals_schema.SymbolFanIn) bool {
    std.debug.assert(left.symbolName.len > 0);
    std.debug.assert(right.symbolName.len > 0);
    if (!std.mem.eql(u8, left.symbolName, right.symbolName)) return false;
    if (!std.mem.eql(u8, left.file, right.file)) return false;
    if (left.line != right.line) return false;
    if (left.callerFiles != right.callerFiles) return false;
    if (left.totalRefs != right.totalRefs) return false;
    return left.signatureOrDefChanged == right.signatureOrDefChanged;
}

const FileScore = struct {
    allocator: std.mem.Allocator,
    path: []const u8,
    score: u32 = 0,
    escape_hatches: u32 = 0,
    weakened_tests: u32 = 0,
    reasons: std.ArrayList([]const u8) = .empty,
    items: *std.ArrayList(signals_schema.SignalItem),

    fn deinitReasons(self: *FileScore) void {
        std.debug.assert(self.reasons.items.len <= review_schema.max_records);
        for (self.reasons.items) |reason| self.allocator.free(reason);
        self.reasons.deinit(self.allocator);
    }

    fn addPoints(self: *FileScore, points: u32) void {
        std.debug.assert(self.score <= std.math.maxInt(u32));
        self.score = self.score +| points;
    }

    fn addReason(
        self: *FileScore,
        comptime format: []const u8,
        args: anytype,
    ) std.mem.Allocator.Error!void {
        std.debug.assert(format.len > 0);
        std.debug.assert(self.reasons.items.len <= review_schema.max_records);
        const text = try std.fmt.allocPrint(self.allocator, format, args);
        for (self.reasons.items) |existing| {
            if (std.mem.eql(u8, existing, text)) {
                self.allocator.free(text);
                return;
            }
        }
        errdefer self.allocator.free(text);
        try self.reasons.append(self.allocator, text);
    }

    fn promote(
        self: *FileScore,
        category: signals_schema.SignalCategory,
        severity: review_schema.FindingSeverity,
        symbol: []const u8,
        line: ?u32,
        comptime title_format: []const u8,
        title_args: anytype,
        comptime reason_format: []const u8,
        reason_args: anytype,
        anchor: ?review_schema.FindingAnchor,
        related: ?[]const u8,
    ) std.mem.Allocator.Error!void {
        std.debug.assert(title_format.len > 0);
        std.debug.assert(reason_format.len > 0);
        const allocator = self.allocator;
        const id = try itemIdAlloc(allocator, category, self.path, symbol, line);
        if (duplicateItemId(self.items.items, id)) {
            allocator.free(id);
            return;
        }
        errdefer allocator.free(id);
        const title = try std.fmt.allocPrint(allocator, title_format, title_args);
        errdefer allocator.free(title);
        const reason = try std.fmt.allocPrint(allocator, reason_format, reason_args);
        errdefer allocator.free(reason);
        const related_paths = if (related) |extra|
            try allocator.dupe([]const u8, &.{ self.path, extra })
        else
            try singlePathAlloc(allocator, self.path);
        errdefer allocator.free(related_paths);
        try self.items.append(allocator, .{
            .id = id,
            .category = category,
            .severity = severity,
            .title = title,
            .reason = reason,
            .anchor = anchor,
            .relatedPaths = related_paths,
        });
    }
};

fn scoreFile(
    allocator: std.mem.Allocator,
    raw: RawFile,
    missing_co_changes: []const signals_schema.MissingCoChange,
    config: signals_config.ReviewConfig,
    items: *std.ArrayList(signals_schema.SignalItem),
    summary: *signals_schema.SignalsSummary,
) !signals_schema.FileSignals {
    std.debug.assert(raw.path.len > 0);
    std.debug.assert(config.history.days > 0);
    const churn_touches = raw.churnTouches orelse 0;

    if (raw.noiseKind != null) return noiseFileSignals(raw, churn_touches, summary);

    const functions = try convertFunctions(allocator, raw.functions);
    errdefer freeFunctionDeltas(allocator, functions);
    const fan_in_symbols = try dedupeSymbolsAlloc(allocator, raw.changedSymbols);
    defer if (fan_in_symbols.len > 0) allocator.free(fan_in_symbols);
    const changed_symbols = try convertChangedSymbolsAlloc(allocator, fan_in_symbols);
    errdefer if (changed_symbols.len > 0) allocator.free(changed_symbols);

    var score: FileScore = .{ .allocator = allocator, .path = raw.path, .items = items };
    errdefer score.deinitReasons();

    const is_hotspot = raw.isHotspot orelse (churn_touches >= config.thresholds.hotspot_touches);
    try promoteAll(&score, raw, fan_in_symbols, is_hotspot, missing_co_changes, config, summary);

    const escape_hatch_count = score.escape_hatches +| emptyCatchTotal(raw.functions);
    const tier = tallySummary(&score, escape_hatch_count, summary);

    const reasons = try score.reasons.toOwnedSlice(allocator);
    return .{
        .path = raw.path,
        .riskTier = tier,
        .riskScore = score.score,
        .riskReasons = reasons,
        .noiseKind = null,
        .churnTouches = churn_touches,
        .isHotspot = is_hotspot,
        .highRiskPathCategory = raw.highRiskPathCategory,
        .hasMatchingTestChange = raw.hasMatchingTestChange,
        .escapeHatchCount = escape_hatch_count,
        .maxFanIn = raw.maxFanIn,
        .functions = functions,
        .changedSymbols = changed_symbols,
    };
}

fn noiseFileSignals(
    raw: RawFile,
    churn_touches: u32,
    summary: *signals_schema.SignalsSummary,
) signals_schema.FileSignals {
    std.debug.assert(raw.path.len > 0);
    std.debug.assert(raw.noiseKind != null);
    std.debug.assert(summary.noiseFiles <= std.math.maxInt(u32));
    summary.noiseFiles +|= 1;
    return .{
        .path = raw.path,
        .riskTier = .noise,
        .riskScore = 0,
        .riskReasons = &.{},
        .noiseKind = raw.noiseKind,
        .churnTouches = churn_touches,
        .isHotspot = raw.isHotspot orelse false,
        .highRiskPathCategory = raw.highRiskPathCategory,
        .hasMatchingTestChange = raw.hasMatchingTestChange,
        .escapeHatchCount = 0,
        .maxFanIn = raw.maxFanIn,
        .functions = &.{},
        .changedSymbols = &.{},
    };
}

fn tallySummary(
    score: *const FileScore,
    escape_hatch_count: u32,
    summary: *signals_schema.SignalsSummary,
) signals_schema.RiskTier {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(score.weakened_tests <= std.math.maxInt(u32));
    summary.weakenedTests +|= score.weakened_tests;
    summary.escapeHatches +|= escape_hatch_count;
    const tier = riskTier(score.score);
    switch (tier) {
        .high => summary.highRiskFiles +|= 1,
        .medium => summary.mediumRiskFiles +|= 1,
        .low => summary.lowRiskFiles +|= 1,
        .noise => unreachable,
    }
    return tier;
}

fn promoteAll(
    score: *FileScore,
    raw: RawFile,
    changed_symbols: []const signals_schema.FanInSymbol,
    is_hotspot: bool,
    missing_co_changes: []const signals_schema.MissingCoChange,
    config: signals_config.ReviewConfig,
    summary: *signals_schema.SignalsSummary,
) !void {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(raw.functions.len <= review_schema.max_records);
    for (raw.functions) |function| try promoteFunction(score, function, config.thresholds);
    try promoteFileSignals(
        score,
        raw,
        changed_symbols,
        is_hotspot,
        missing_co_changes,
        config,
        summary,
    );
}

fn promoteFileSignals(
    score: *FileScore,
    raw: RawFile,
    changed_symbols: []const signals_schema.FanInSymbol,
    is_hotspot: bool,
    missing_co_changes: []const signals_schema.MissingCoChange,
    config: signals_config.ReviewConfig,
    summary: *signals_schema.SignalsSummary,
) !void {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(config.history.days > 0);
    std.debug.assert(changed_symbols.len <= review_schema.max_records);
    try promoteHotspot(score, raw, is_hotspot, config);
    try promoteHighRiskPath(score, raw, summary);
    try promoteTestGap(score, raw, summary);
    try promoteWeakenedTests(score, raw);
    try promoteEscapeHatches(score, raw);
    try promoteCoChanges(score, raw.path, missing_co_changes, config.thresholds);
    try promoteFanIn(score, raw, changed_symbols, config.thresholds);
}

fn promoteFunction(
    score: *FileScore,
    function: RawFunction,
    thresholds: signals_config.ThresholdConfig,
) !void {
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.startLine > 0);
    std.debug.assert(function.endLine >= function.startLine);
    try promoteComplexity(score, function, thresholds);
    try promoteNesting(score, function, thresholds);
    try promoteFunctionLength(score, function, thresholds);
    try promoteApiChange(score, function);
    try promoteEmptyCatch(score, function);
}

fn promoteComplexity(
    score: *FileScore,
    function: RawFunction,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error!void {
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.startLine > 0);
    const cyclomatic_delta = deltaBetween(function.cyclomaticBefore, function.cyclomaticAfter);
    const delta_threshold: i32 = @intCast(thresholds.cyclomatic_delta);
    if (cyclomatic_delta >= delta_threshold and cyclomatic_delta > 0) {
        const delta = @as(u32, @intCast(cyclomatic_delta));
        score.addPoints(delta *| weight_cyclomatic_point);
        try score.addReason("CC +{d}", .{delta});
        try score.promote(
            .complexity,
            .warning,
            function.name,
            function.startLine,
            "Cyclomatic complexity +{d} in {s}",
            .{ delta, function.name },
            "Complexity grew from {d} to {d}.",
            .{ function.cyclomaticBefore, function.cyclomaticAfter },
            functionAnchor(score, function),
            null,
        );
        return;
    }
    if (function.cyclomaticAfter < thresholds.cyclomatic_max) return;
    score.addPoints(function.cyclomaticAfter *| weight_cyclomatic_point);
    try score.addReason("CC {d}", .{function.cyclomaticAfter});
    try score.promote(
        .complexity,
        .warning,
        function.name,
        function.startLine,
        "Cyclomatic complexity {d} in {s}",
        .{ function.cyclomaticAfter, function.name },
        "Complexity of {d} exceeds the {d} ceiling.",
        .{ function.cyclomaticAfter, thresholds.cyclomatic_max },
        functionAnchor(score, function),
        null,
    );
}

fn promoteNesting(
    score: *FileScore,
    function: RawFunction,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error!void {
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.startLine > 0);
    const nesting_delta = deltaBetween(function.maxNestingBefore, function.maxNestingAfter);
    if (nesting_delta <= 0) return;
    if (function.maxNestingAfter < thresholds.nesting_min) return;
    score.addPoints(@as(u32, @intCast(nesting_delta)) *| weight_nesting_level);
    try score.addReason("Nesting {d}", .{function.maxNestingAfter});
    try score.promote(
        .nesting,
        .warning,
        function.name,
        function.startLine,
        "Nesting depth {d} in {s}",
        .{ function.maxNestingAfter, function.name },
        "Nesting grew from {d} to {d}.",
        .{ function.maxNestingBefore, function.maxNestingAfter },
        functionAnchor(score, function),
        null,
    );
}

fn promoteFunctionLength(
    score: *FileScore,
    function: RawFunction,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error!void {
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.startLine > 0);
    if (function.lineCountAfter < thresholds.function_lines_max) return;
    score.addPoints(function.lineCountAfter);
    try score.addReason("{d} lines", .{function.lineCountAfter});
    try score.promote(
        .function_length,
        .suggestion,
        function.name,
        function.startLine,
        "Function length {d} lines in {s}",
        .{ function.lineCountAfter, function.name },
        "Length grew from {d} to {d} lines.",
        .{ function.lineCountBefore, function.lineCountAfter },
        functionAnchor(score, function),
        null,
    );
}

fn promoteApiChange(
    score: *FileScore,
    function: RawFunction,
) std.mem.Allocator.Error!void {
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.startLine > 0);
    if (!function.signatureChanged) return;
    if (!function.isPublic and !function.isPublicBefore) return;
    score.addPoints(weight_public_api_change);
    try score.addReason("Public API changed", .{});
    if (function.isPublic) {
        try score.promote(
            .api_change,
            .warning,
            function.name,
            function.startLine,
            "Public API changed: {s}",
            .{function.name},
            "Signature changed for public function {s}.",
            .{function.name},
            functionAnchor(score, function),
            null,
        );
        return;
    }
    try score.promote(
        .api_change,
        .warning,
        function.name,
        function.startLine,
        "Public API changed: {s}",
        .{function.name},
        "Public function {s} narrowed its visibility.",
        .{function.name},
        functionAnchor(score, function),
        null,
    );
}

fn promoteEmptyCatch(
    score: *FileScore,
    function: RawFunction,
) std.mem.Allocator.Error!void {
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.startLine > 0);
    if (function.emptyCatchAdded == 0) return;
    std.debug.assert(function.emptyCatchAdded > 0);
    const line = if (function.emptyCatchLine > 0) function.emptyCatchLine else function.startLine;
    std.debug.assert(line >= function.startLine);
    std.debug.assert(line <= function.endLine);
    score.addPoints(weight_escape_hatch *| function.emptyCatchAdded);
    try score.addReason("Empty catch ({d})", .{function.emptyCatchAdded});
    try score.promote(
        .escape_hatch,
        .warning,
        function.name,
        line,
        "Empty catch in {s}",
        .{function.name},
        "{d} empty catch blocks swallow errors.",
        .{function.emptyCatchAdded},
        .{
            .file = score.path,
            .side = .new,
            .startLine = line,
            .endLine = line,
        },
        null,
    );
}

fn functionAnchor(score: *FileScore, function: RawFunction) review_schema.FindingAnchor {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(function.startLine > 0);
    return .{
        .file = score.path,
        .side = .new,
        .startLine = function.startLine,
        .endLine = function.endLine,
    };
}

fn promoteHotspot(
    score: *FileScore,
    raw: RawFile,
    is_hotspot: bool,
    config: signals_config.ReviewConfig,
) std.mem.Allocator.Error!void {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(raw.path.len > 0);
    if (!is_hotspot) return;
    const churn_touches = raw.churnTouches orelse 0;
    score.addPoints(weight_hotspot);
    try score.addReason("Hotspot ({d} touches)", .{churn_touches});
    try score.promote(
        .hotspot,
        .suggestion,
        "file",
        null,
        "Hotspot: {s}",
        .{raw.path},
        "Touched {d} times within {d} days.",
        .{ churn_touches, config.history.days },
        null,
        null,
    );
}

fn promoteHighRiskPath(
    score: *FileScore,
    raw: RawFile,
    summary: *signals_schema.SignalsSummary,
) std.mem.Allocator.Error!void {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(raw.path.len > 0);
    const category = raw.highRiskPathCategory orelse return;
    const category_name = @tagName(category);
    score.addPoints(weight_high_risk_path);
    try score.addReason("High-risk path ({s})", .{category_name});
    try score.promote(
        .high_risk_path,
        .warning,
        category_name,
        null,
        "High-risk path: {s}",
        .{category_name},
        "{s} changed under a {s} path.",
        .{ raw.path, category_name },
        null,
        null,
    );
    summary.highRiskPaths +|= 1;
}

fn promoteTestGap(
    score: *FileScore,
    raw: RawFile,
    summary: *signals_schema.SignalsSummary,
) std.mem.Allocator.Error!void {
    std.debug.assert(score.path.len > 0);
    std.debug.assert(raw.path.len > 0);
    const matched = raw.hasMatchingTestChange orelse return;
    if (matched) return;
    score.addPoints(weight_test_gap);
    try score.addReason("No test change", .{});
    try score.promote(
        .test_gap,
        .suggestion,
        "test",
        null,
        "No test change for {s}",
        .{raw.path},
        "Source changed without a matching test update.",
        .{},
        null,
        null,
    );
    summary.untestedFiles +|= 1;
}

fn promoteWeakenedTests(
    score: *FileScore,
    raw: RawFile,
) !void {
    std.debug.assert(raw.path.len > 0);
    std.debug.assert(score.path.len > 0);
    if (raw.weakenedTests.len == 0) return;
    const allocator = score.allocator;
    const entries = try allocator.dupe(WeakenedTest, raw.weakenedTests);
    defer allocator.free(entries);
    std.mem.sort(WeakenedTest, entries, {}, weakenedTestLessThan);
    var index: usize = 0;
    while (index < entries.len) {
        const line = entries[index].line;
        std.debug.assert(line > 0);
        var end = index;
        while (end < entries.len and entries[end].line == line) end += 1;
        const group = entries[index..end];
        const count = uniqueWeakenedTestCount(group);
        std.debug.assert(count > 0);
        var buffer: [max_kind_bytes]u8 = undefined;
        const kinds = joinedWeakenedKinds(&buffer, group);
        score.addPoints(weight_weakened_test *| count);
        try score.addReason("Weakened test ({s})", .{kinds});
        if (count == 1 and group[0].reason.len > 0) {
            try score.promote(
                .weakened_test,
                .critical,
                "",
                line,
                "Weakened test on line {d}",
                .{line},
                "Weakened test ({s}): {s}",
                .{ group[0].kind, group[0].reason },
                lineAnchor(score.path, line),
                null,
            );
        } else {
            try score.promote(
                .weakened_test,
                .critical,
                "",
                line,
                "Weakened test on line {d}",
                .{line},
                "Weakened test ({s})",
                .{kinds},
                lineAnchor(score.path, line),
                null,
            );
        }
        score.weakened_tests +|= count;
        index = end;
    }
}

fn promoteEscapeHatches(
    score: *FileScore,
    raw: RawFile,
) !void {
    std.debug.assert(raw.path.len > 0);
    std.debug.assert(score.path.len > 0);
    if (raw.escapeHatches.len == 0) return;
    const allocator = score.allocator;
    const entries = try allocator.alloc(EscapeHatch, raw.escapeHatches.len);
    defer allocator.free(entries);
    var kept: usize = 0;
    for (raw.escapeHatches) |entry| {
        std.debug.assert(entry.line > 0);
        if (raw.astEmptyCatch and isAstEmptyCatchKind(entry.kind)) continue;
        entries[kept] = entry;
        kept += 1;
    }
    const sorted = entries[0..kept];
    if (sorted.len == 0) return;
    std.mem.sort(EscapeHatch, sorted, {}, escapeHatchLessThan);
    var index: usize = 0;
    while (index < sorted.len) {
        const line = sorted[index].line;
        std.debug.assert(line > 0);
        var end = index;
        while (end < sorted.len and sorted[end].line == line) end += 1;
        const group = sorted[index..end];
        const count = uniqueEscapeHatchGroupCount(group);
        std.debug.assert(count > 0);
        var buffer: [max_kind_bytes]u8 = undefined;
        const kinds = joinedEscapeKinds(&buffer, group);
        score.addPoints(weight_escape_hatch *| count);
        try score.addReason("Escape hatch ({s})", .{kinds});
        try score.promote(
            .escape_hatch,
            .warning,
            "",
            line,
            "Escape hatch on line {d}",
            .{line},
            "Escape hatch ({s}) on line {d}.",
            .{ kinds, line },
            lineAnchor(score.path, line),
            null,
        );
        score.escape_hatches +|= count;
        index = end;
    }
}

fn promoteCoChanges(
    score: *FileScore,
    path: []const u8,
    missing_co_changes: []const signals_schema.MissingCoChange,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error!void {
    std.debug.assert(path.len > 0);
    std.debug.assert(thresholds.co_change_min_confidence_pct <= 100);
    for (missing_co_changes) |co_change| {
        if (!std.mem.eql(u8, co_change.changedPath, path)) continue;
        if (co_change.confidencePct < thresholds.co_change_min_confidence_pct) continue;
        if (co_change.coChangeCount < thresholds.co_change_min_commits) continue;
        score.addPoints(weight_missing_co_change);
        try score.addReason("Missing co-change ({s})", .{co_change.expectedPath});
        try score.promote(
            .missing_co_change,
            .suggestion,
            co_change.expectedPath,
            null,
            "Missing co-change: {s}",
            .{co_change.expectedPath},
            "Edited together in {d}% of {d} touches.",
            .{ co_change.confidencePct, co_change.totalTouches },
            null,
            co_change.expectedPath,
        );
    }
}

fn promoteFanIn(
    score: *FileScore,
    raw: RawFile,
    changed_symbols: []const signals_schema.FanInSymbol,
    thresholds: signals_config.ThresholdConfig,
) std.mem.Allocator.Error!void {
    std.debug.assert(raw.path.len > 0);
    std.debug.assert(changed_symbols.len <= review_schema.max_records);
    var top_fan_in: u32 = 0;
    for (changed_symbols) |entry| {
        std.debug.assert(entry.symbol.line > 0);
        if (entry.symbol.callerFiles > top_fan_in) top_fan_in = entry.symbol.callerFiles;
    }
    if (raw.maxFanIn) |fan_in| {
        if (fan_in > top_fan_in) top_fan_in = fan_in;
    }
    if (top_fan_in == 0 or top_fan_in < thresholds.fan_in_high) return;

    score.addPoints(top_fan_in *| weight_caller_file);
    try score.addReason("{d} callers", .{top_fan_in});

    for (changed_symbols) |entry| {
        const symbol = entry.symbol;
        if (symbol.callerFiles < thresholds.fan_in_high) continue;
        const severity: review_schema.FindingSeverity =
            if (symbol.signatureOrDefChanged) .critical else .warning;
        try score.promote(
            .blast_radius,
            severity,
            symbol.symbolName,
            symbol.line,
            "{d} callers of {s}",
            .{ symbol.callerFiles, symbol.symbolName },
            "{s} is referenced from {d} other files in {d} refs.",
            .{ symbol.symbolName, symbol.callerFiles, symbol.totalRefs },
            .{
                .file = symbol.file,
                .side = entry.side,
                .startLine = symbol.line,
                .endLine = symbol.line,
            },
            null,
        );
    }
}

fn convertFunctions(
    allocator: std.mem.Allocator,
    raw_functions: []const RawFunction,
) std.mem.Allocator.Error![]const signals_schema.FunctionDelta {
    std.debug.assert(raw_functions.len <= review_schema.max_records);
    const deltas = try allocator.alloc(signals_schema.FunctionDelta, raw_functions.len);
    var named: usize = 0;
    errdefer {
        for (deltas[0..named]) |delta| allocator.free(delta.name);
        allocator.free(deltas);
    }

    for (raw_functions, 0..) |function, index| {
        std.debug.assert(function.name.len > 0);
        std.debug.assert(function.startLine > 0);
        std.debug.assert(function.endLine >= function.startLine);
        deltas[index] = .{
            .name = try allocator.dupe(u8, function.name),
            .startLine = function.startLine,
            .endLine = function.endLine,
            .cyclomaticBefore = function.cyclomaticBefore,
            .cyclomaticAfter = function.cyclomaticAfter,
            .cyclomaticDelta = deltaBetween(function.cyclomaticBefore, function.cyclomaticAfter),
            .maxNestingBefore = function.maxNestingBefore,
            .maxNestingAfter = function.maxNestingAfter,
            .maxNestingDelta = deltaBetween(function.maxNestingBefore, function.maxNestingAfter),
            .lineCountBefore = function.lineCountBefore,
            .lineCountAfter = function.lineCountAfter,
            .lineCountDelta = deltaBetween(function.lineCountBefore, function.lineCountAfter),
            .paramCountBefore = function.paramCountBefore,
            .paramCountAfter = function.paramCountAfter,
            .signatureChanged = function.signatureChanged,
            .isPublic = function.isPublic,
            .emptyCatchAdded = function.emptyCatchAdded,
        };
        named += 1;
    }
    return deltas;
}

fn emptyCatchTotal(raw_functions: []const RawFunction) u32 {
    std.debug.assert(raw_functions.len <= review_schema.max_records);
    var total: u32 = 0;
    for (raw_functions) |function| {
        std.debug.assert(function.emptyCatchAdded <= std.math.maxInt(u32));
        total +|= function.emptyCatchAdded;
    }
    return total;
}

fn uniqueEscapeHatchGroupCount(group: []const EscapeHatch) u32 {
    std.debug.assert(group.len <= review_schema.max_records);
    std.debug.assert(group.len > 0);
    var total: u32 = 0;
    var previous_kind: []const u8 = "";
    for (group, 0..) |entry, index| {
        std.debug.assert(entry.kind.len > 0);
        if (index > 0 and std.mem.eql(u8, previous_kind, entry.kind)) continue;
        total +|= 1;
        previous_kind = entry.kind;
    }
    return total;
}

fn uniqueWeakenedTestCount(group: []const WeakenedTest) u32 {
    std.debug.assert(group.len <= review_schema.max_records);
    std.debug.assert(group.len > 0);
    var total: u32 = 0;
    var previous: ?WeakenedTest = null;
    for (group) |entry| {
        std.debug.assert(entry.kind.len > 0);
        if (previous) |prior| {
            const same_kind = std.mem.eql(u8, prior.kind, entry.kind);
            if (same_kind and std.mem.eql(u8, prior.reason, entry.reason)) continue;
        }
        total +|= 1;
        previous = entry;
    }
    return total;
}

fn joinedEscapeKinds(buffer: []u8, group: []const EscapeHatch) []const u8 {
    std.debug.assert(buffer.len > 0);
    std.debug.assert(group.len > 0);
    var writer = std.Io.Writer.fixed(buffer);
    var previous_kind: []const u8 = "";
    var first = true;
    for (group) |entry| {
        if (!first and std.mem.eql(u8, previous_kind, entry.kind)) continue;
        if (!first) writer.writeAll(", ") catch break;
        writer.writeAll(entry.kind) catch break;
        previous_kind = entry.kind;
        first = false;
    }
    return writer.buffered();
}

fn joinedWeakenedKinds(buffer: []u8, group: []const WeakenedTest) []const u8 {
    std.debug.assert(buffer.len > 0);
    std.debug.assert(group.len > 0);
    var writer = std.Io.Writer.fixed(buffer);
    var previous_kind: []const u8 = "";
    var first = true;
    for (group) |entry| {
        if (!first and std.mem.eql(u8, previous_kind, entry.kind)) continue;
        if (!first) writer.writeAll(", ") catch break;
        writer.writeAll(entry.kind) catch break;
        previous_kind = entry.kind;
        first = false;
    }
    return writer.buffered();
}

fn escapeHatchLessThan(_: void, left: EscapeHatch, right: EscapeHatch) bool {
    std.debug.assert(left.line > 0);
    std.debug.assert(right.line > 0);
    if (left.line != right.line) return left.line < right.line;
    return std.mem.order(u8, left.kind, right.kind) == .lt;
}

fn weakenedTestLessThan(_: void, left: WeakenedTest, right: WeakenedTest) bool {
    std.debug.assert(left.line > 0);
    std.debug.assert(right.line > 0);
    if (left.line != right.line) return left.line < right.line;
    const kind_order = std.mem.order(u8, left.kind, right.kind);
    if (kind_order != .eq) return kind_order == .lt;
    return std.mem.order(u8, left.reason, right.reason) == .lt;
}

fn lineAnchor(path: []const u8, line: u32) review_schema.FindingAnchor {
    std.debug.assert(path.len > 0);
    std.debug.assert(line > 0);
    return .{ .file = path, .side = .new, .startLine = line, .endLine = line };
}

pub fn riskTier(score: u32) signals_schema.RiskTier {
    std.debug.assert(high_risk_score > medium_risk_score);
    std.debug.assert(medium_risk_score > 0);
    if (score >= high_risk_score) return .high;
    if (score >= medium_risk_score) return .medium;
    return .low;
}

fn deltaBetween(before: u32, after: u32) i32 {
    std.debug.assert(before <= std.math.maxInt(i32));
    std.debug.assert(after <= std.math.maxInt(i32));
    const before_signed: i32 = @intCast(before);
    const after_signed: i32 = @intCast(after);
    return after_signed - before_signed;
}

fn countCategory(
    items: []const signals_schema.SignalItem,
    category: signals_schema.SignalCategory,
) u32 {
    std.debug.assert(items.len <= review_schema.max_records);
    var total: u32 = 0;
    for (items) |item| {
        std.debug.assert(item.title.len > 0);
        if (item.category == category) total +|= 1;
    }
    return total;
}

fn itemIdAlloc(
    allocator: std.mem.Allocator,
    category: signals_schema.SignalCategory,
    path: []const u8,
    symbol: []const u8,
    line: ?u32,
) std.mem.Allocator.Error![]const u8 {
    std.debug.assert(path.len > 0);
    if (line) |value| {
        std.debug.assert(value > 0);
        if (symbol.len > 0) {
            return std.fmt.allocPrint(
                allocator,
                "sig:{s}:{s}:{d}:{s}",
                .{ @tagName(category), path, value, symbol },
            );
        }
        return std.fmt.allocPrint(
            allocator,
            "sig:{s}:{s}:{d}",
            .{ @tagName(category), path, value },
        );
    }
    std.debug.assert(symbol.len > 0);
    return std.fmt.allocPrint(allocator, "sig:{s}:{s}:{s}", .{ @tagName(category), path, symbol });
}

fn singlePathAlloc(
    allocator: std.mem.Allocator,
    path: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    std.debug.assert(path.len <= review_schema.max_string_bytes);
    std.debug.assert(path.len > 0);
    const paths = try allocator.alloc([]const u8, 1);
    paths[0] = path;
    return paths;
}

fn itemLessThan(_: void, left: signals_schema.SignalItem, right: signals_schema.SignalItem) bool {
    std.debug.assert(left.id.len > 0);
    std.debug.assert(right.id.len > 0);
    const left_severity = @backingInt(left.severity);
    const right_severity = @backingInt(right.severity);
    if (left_severity != right_severity) return left_severity < right_severity;
    const left_file = anchorFile(left);
    const right_file = anchorFile(right);
    const file_order = std.mem.order(u8, left_file, right_file);
    if (file_order != .eq) return file_order == .lt;
    const left_line = anchorLine(left);
    const right_line = anchorLine(right);
    if (left_line != right_line) return left_line < right_line;
    return std.mem.order(u8, left.id, right.id) == .lt;
}

fn anchorFile(item: signals_schema.SignalItem) []const u8 {
    std.debug.assert(item.relatedPaths.len <= review_schema.max_records);
    std.debug.assert(item.id.len > 0);
    if (item.anchor) |anchor| return anchor.file;
    if (item.relatedPaths.len > 0) return item.relatedPaths[0];
    return "";
}

fn anchorLine(item: signals_schema.SignalItem) u32 {
    std.debug.assert(item.title.len > 0);
    std.debug.assert(item.id.len > 0);
    if (item.anchor) |anchor| return anchor.startLine;
    return 0;
}
