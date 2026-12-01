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
    functions: []FunctionDelta,
    changedSymbols: []SymbolFanIn,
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
    missingCoChanges: []MissingCoChange,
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
    files: []FileSignals,
    items: []SignalItem,
};

pub fn validateSignals(signals: *const ReviewSignals) review_schema.ReviewError!void {
    try requireCount(signals.files.len);
    try requireCount(signals.items.len);
    try validateSummary(&signals.summary);
    for (signals.files) |file| {
        try validateFile(&file);
    }
    for (signals.items) |item| {
        try validateItem(&item);
    }
}

fn validateSummary(summary: *const SignalsSummary) review_schema.ReviewError!void {
    try requireCount(summary.missingCoChanges.len);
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
}

fn validateSymbol(symbol: *const SymbolFanIn) review_schema.ReviewError!void {
    try requireText(symbol.symbolName);
    try requireText(symbol.file);
    if (symbol.line == 0) return error.InvalidDocument;
}

fn validateItem(item: *const SignalItem) review_schema.ReviewError!void {
    try requireText(item.id);
    try requireText(item.title);
    try requireText(item.reason);
    try requireCount(item.relatedPaths.len);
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
    if (value.len == 0 or value.len > review_schema.max_string_bytes) return error.InvalidDocument;
}

fn requireCount(value: usize) review_schema.ReviewError!void {
    if (value > review_schema.max_records) return error.InvalidDocument;
}
