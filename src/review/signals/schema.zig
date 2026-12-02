const std = @import("std");
const review_schema = @import("../review_schema.zig");

pub const RiskTier = enum { high, medium, low, noise };

pub const NoiseKind = enum { lockfile, generated, rename_only, formatting_only };

pub const HighRiskPathKind = enum { migration, auth, config, ci, schema };

pub const SignalCategory = enum {
    complexity,
    nesting,
    function_length,
    api_change,
    hotspot,
    missing_co_change,
    test_gap,
    weakened_test,
    escape_hatch,
    high_risk_path,
    blast_radius,
};

pub const MissingCoChange = struct {
    changedPath: []const u8,
    expectedPath: []const u8,
    confidencePct: u8,
    coChangeCount: u32,
    totalTouches: u32,
};

pub const FunctionDelta = struct {
    name: []const u8,
    startLine: u32,
    endLine: u32,
    cyclomaticBefore: u32,
    cyclomaticAfter: u32,
    cyclomaticDelta: i32,
    maxNestingBefore: u32,
    maxNestingAfter: u32,
    maxNestingDelta: i32,
    lineCountBefore: u32,
    lineCountAfter: u32,
    lineCountDelta: i32,
    paramCountBefore: u32,
    paramCountAfter: u32,
    signatureChanged: bool,
    isPublic: bool,
    emptyCatchAdded: u32,
};

pub const SymbolFanIn = struct {
    symbolName: []const u8,
    file: []const u8,
    line: u32,
    callerFiles: u32,
    totalRefs: u32,
    signatureOrDefChanged: bool,
};

pub const FanInSymbol = struct {
    symbol: SymbolFanIn,
    side: review_schema.AnchorSide = .new,
};

pub const FileSignals = struct {
    path: []const u8,
    riskTier: RiskTier,
    riskScore: u32,
    riskReasons: []const []const u8,
    noiseKind: ?NoiseKind = null,
    churnTouches: u32,
    isHotspot: bool,
    highRiskPathCategory: ?HighRiskPathKind = null,
    hasMatchingTestChange: ?bool = null,
    escapeHatchCount: u32,
    maxFanIn: ?u32 = null,
    functions: []const FunctionDelta,
    changedSymbols: []const SymbolFanIn,
};

pub const SignalItem = struct {
    id: []const u8,
    category: SignalCategory,
    severity: review_schema.FindingSeverity,
    title: []const u8,
    reason: []const u8,
    anchor: ?review_schema.FindingAnchor = null,
    relatedPaths: []const []const u8,
};

pub const SignalsSummary = struct {
    highRiskFiles: u32,
    mediumRiskFiles: u32,
    lowRiskFiles: u32,
    noiseFiles: u32,
    complexitySpikes: u32,
    missingCoChanges: []const MissingCoChange,
    untestedFiles: u32,
    weakenedTests: u32,
    escapeHatches: u32,
    highRiskPaths: u32,
    historyAvailable: bool,
    historyDays: u32,
    historyCommitCap: u32,
};

pub const ReviewSignals = struct {
    summary: SignalsSummary,
    files: []const FileSignals,
    items: []const SignalItem,

    pub fn deinit(self: *ReviewSignals, allocator: std.mem.Allocator) void {
        for (self.files) |file| {
            for (file.riskReasons) |reason| allocator.free(reason);
            if (file.riskReasons.len > 0) allocator.free(file.riskReasons);
            for (file.functions) |function| allocator.free(function.name);
            if (file.functions.len > 0) allocator.free(file.functions);
            if (file.changedSymbols.len > 0) allocator.free(file.changedSymbols);
        }
        if (self.files.len > 0) allocator.free(self.files);
        for (self.items) |item| {
            allocator.free(item.id);
            allocator.free(item.title);
            allocator.free(item.reason);
            if (item.relatedPaths.len > 0) allocator.free(item.relatedPaths);
        }
        if (self.items.len > 0) allocator.free(self.items);
        for (self.summary.missingCoChanges) |co_change| {
            allocator.free(co_change.changedPath);
            allocator.free(co_change.expectedPath);
        }
        if (self.summary.missingCoChanges.len > 0) allocator.free(self.summary.missingCoChanges);
        self.files = &.{};
        self.items = &.{};
        self.summary.missingCoChanges = &.{};
        std.debug.assert(self.files.len == 0);
        std.debug.assert(self.items.len == 0);
    }
};

pub fn validateSignals(signals: *const ReviewSignals) review_schema.ReviewError!void {
    try requireCount(signals.files.len);
    try requireCount(signals.items.len);
    std.debug.assert(signals.files.len <= review_schema.max_records);
    std.debug.assert(signals.items.len <= review_schema.max_records);
    try validateSummary(&signals.summary);
    for (signals.files) |file| {
        try validateFile(&file);
    }
    try requireUniqueIds(signals.items);
    for (signals.items) |item| {
        try validateItem(&item);
    }
}

fn requireUniqueIds(items: []const SignalItem) review_schema.ReviewError!void {
    std.debug.assert(items.len <= review_schema.max_records);
    std.debug.assert(items.len <= std.math.maxInt(u32));
    for (items, 0..) |item, index| {
        try requireText(item.id);
        for (items[0..index]) |prior| {
            if (prior.id.len != item.id.len) continue;
            if (std.mem.eql(u8, prior.id, item.id)) return error.InvalidDocument;
        }
    }
}

pub fn validateUniqueIds(
    allocator: std.mem.Allocator,
    items: []const SignalItem,
) review_schema.ReviewError!void {
    std.debug.assert(items.len <= review_schema.max_records);
    std.debug.assert(items.len <= std.math.maxInt(u32));
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);
    try seen.ensureTotalCapacity(allocator, @intCast(items.len));
    for (items) |item| {
        const entry = seen.getOrPutAssumeCapacity(item.id);
        if (entry.found_existing) return error.InvalidDocument;
    }
}

fn validateSummary(summary: *const SignalsSummary) review_schema.ReviewError!void {
    try requireCount(summary.missingCoChanges.len);
    std.debug.assert(summary.missingCoChanges.len <= review_schema.max_records);
    std.debug.assert(summary.escapeHatches <= std.math.maxInt(u32));
    for (summary.missingCoChanges) |co_change| {
        try requireText(co_change.changedPath);
        try requireText(co_change.expectedPath);
        if (co_change.confidencePct > 100) return error.InvalidDocument;
        if (co_change.coChangeCount > co_change.totalTouches) return error.InvalidDocument;
    }
}

fn validateFile(file: *const FileSignals) review_schema.ReviewError!void {
    try requireText(file.path);
    try requireCount(file.riskReasons.len);
    std.debug.assert(file.path.len <= review_schema.max_string_bytes);
    std.debug.assert(file.riskReasons.len <= review_schema.max_records);
    for (file.riskReasons) |reason| {
        try requireText(reason);
    }
    try requireCount(file.functions.len);
    for (file.functions) |function| {
        try validateFunction(&function);
    }
    try requireCount(file.changedSymbols.len);
    for (file.changedSymbols) |symbol| {
        try validateSymbol(&symbol);
    }
}

fn validateFunction(function: *const FunctionDelta) review_schema.ReviewError!void {
    try requireText(function.name);
    if (function.startLine == 0 or function.endLine < function.startLine) {
        return error.InvalidDocument;
    }
    std.debug.assert(function.name.len > 0);
    std.debug.assert(function.endLine >= function.startLine);
}

fn validateSymbol(symbol: *const SymbolFanIn) review_schema.ReviewError!void {
    try requireText(symbol.symbolName);
    try requireText(symbol.file);
    if (symbol.line == 0) return error.InvalidDocument;
    std.debug.assert(symbol.symbolName.len > 0);
    std.debug.assert(symbol.line > 0);
}

fn validateItem(item: *const SignalItem) review_schema.ReviewError!void {
    try requireText(item.id);
    try requireText(item.title);
    try requireText(item.reason);
    try requireCount(item.relatedPaths.len);
    std.debug.assert(item.id.len > 0);
    std.debug.assert(item.relatedPaths.len <= review_schema.max_records);
    for (item.relatedPaths) |path| {
        try requireText(path);
    }
    if (item.anchor) |anchor| {
        try requireText(anchor.file);
        if (anchor.side != .file and (anchor.startLine == 0 or anchor.endLine < anchor.startLine)) {
            return error.InvalidDocument;
        }
    }
}

fn requireText(value: []const u8) review_schema.ReviewError!void {
    std.debug.assert(review_schema.max_string_bytes > 0);
    std.debug.assert(review_schema.max_records > 0);
    if (value.len == 0 or value.len > review_schema.max_string_bytes) return error.InvalidDocument;
}

fn requireCount(value: usize) review_schema.ReviewError!void {
    std.debug.assert(review_schema.max_records > 0);
    std.debug.assert(value <= std.math.maxInt(usize));
    if (value > review_schema.max_records) return error.InvalidDocument;
}
