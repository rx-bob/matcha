const std = @import("std");
const scorer = @import("../../../src/review/signals/scorer.zig");
const config_mod = @import("../../../src/review/signals/config.zig");
const schema = @import("../../../src/review/signals/schema.zig");
const review_schema = @import("../../../src/review/review_schema.zig");

const default_history_days: u32 = 365;
const default_history_cap: u32 = 2000;

fn rawInputs(files: []const scorer.RawFile) scorer.RawInputs {
    return .{
        .files = files,
        .historyDays = default_history_days,
        .historyCommitCap = default_history_cap,
    };
}

fn reasonPresent(reasons: []const []const u8, expected: []const u8) bool {
    for (reasons) |reason| {
        if (std.mem.eql(u8, reason, expected)) return true;
    }
    return false;
}

fn reasonContains(reasons: []const []const u8, fragment: []const u8) bool {
    for (reasons) |reason| {
        if (std.mem.indexOf(u8, reason, fragment) != null) return true;
    }
    return false;
}

test "scorer overrides every metric for noise files" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const files = [_]scorer.RawFile{.{
        .path = "assets/generated/client.js",
        .noiseKind = .generated,
        .churnTouches = 42,
        .isHotspot = true,
        .highRiskPathCategory = .auth,
        .hasMatchingTestChange = false,
        .escapeHatches = &.{.{ .line = 4, .kind = "unwrap" }},
        .weakenedTests = &.{.{ .line = 9, .kind = "skip", .reason = "test skipped" }},
        .maxFanIn = 40,
        .functions = &.{.{
            .name = "render",
            .startLine = 10,
            .endLine = 60,
            .cyclomaticBefore = 2,
            .cyclomaticAfter = 40,
            .maxNestingBefore = 1,
            .maxNestingAfter = 9,
            .lineCountBefore = 20,
            .lineCountAfter = 200,
            .isPublic = true,
            .signatureChanged = true,
        }},
    }};
    const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), .{});
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    try std.testing.expectEqual(@as(usize, 1), signals.files.len);
    const file = signals.files[0];
    try std.testing.expectEqual(schema.RiskTier.noise, file.riskTier);
    try std.testing.expectEqual(@as(u32, 0), file.riskScore);
    try std.testing.expectEqual(@as(usize, 0), file.riskReasons.len);
    try std.testing.expectEqual(@as(usize, 0), file.functions.len);
    try std.testing.expectEqual(@as(usize, 0), file.changedSymbols.len);
    try std.testing.expectEqual(schema.NoiseKind.generated, file.noiseKind.?);
    try std.testing.expectEqual(@as(usize, 0), signals.items.len);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.noiseFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.highRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.mediumRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.lowRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.escapeHatches);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.weakenedTests);
}

test "scorer maps weighted points onto low medium and high tiers" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const files = [_]scorer.RawFile{
        .{ .path = "src/Low.java", .escapeHatches = &.{.{ .line = 7, .kind = "unwrap" }} },
        .{
            .path = "src/Medium.java",
            .highRiskPathCategory = .auth,
            .hasMatchingTestChange = false,
        },
        .{
            .path = "src/High.java",
            .highRiskPathCategory = .auth,
            .churnTouches = 12,
            .hasMatchingTestChange = false,
            .functions = &.{.{
                .name = "run",
                .startLine = 5,
                .endLine = 20,
                .cyclomaticBefore = 3,
                .cyclomaticAfter = 3,
                .signatureChanged = true,
                .isPublic = true,
            }},
        },
    };
    const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), .{});
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    try std.testing.expectEqual(@as(usize, 3), signals.files.len);
    try std.testing.expectEqual(schema.RiskTier.low, signals.files[0].riskTier);
    try std.testing.expectEqual(@as(u32, scorer.weight_escape_hatch), signals.files[0].riskScore);
    try std.testing.expectEqual(schema.RiskTier.medium, signals.files[1].riskTier);
    try std.testing.expectEqual(
        @as(u32, scorer.weight_high_risk_path + scorer.weight_test_gap),
        signals.files[1].riskScore,
    );
    try std.testing.expectEqual(schema.RiskTier.high, signals.files[2].riskTier);
    try std.testing.expectEqual(
        @as(
            u32,
            scorer.weight_high_risk_path + scorer.weight_hotspot +
                scorer.weight_test_gap + scorer.weight_public_api_change,
        ),
        signals.files[2].riskScore,
    );
    try std.testing.expect(signals.files[2].riskScore >= scorer.high_risk_score);
    try std.testing.expect(signals.files[1].riskScore >= scorer.medium_risk_score);
    try std.testing.expect(signals.files[0].riskScore < scorer.medium_risk_score);

    try std.testing.expectEqual(@as(u32, 1), signals.summary.lowRiskFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.mediumRiskFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.highRiskFiles);
    try std.testing.expectEqual(@as(u32, 2), signals.summary.highRiskPaths);
    try std.testing.expectEqual(@as(u32, 2), signals.summary.untestedFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.escapeHatches);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.complexitySpikes);
}

test "scorer emits transparent reasons and stable ordered signal ids" {
    const allocator = std.testing.allocator;
    const path = "src/auth/LoginService.java";
    const symbols = [_]schema.FanInSymbol{.{
        .symbol = .{
            .symbolName = "LoginService#capture",
            .file = path,
            .line = 40,
            .callerFiles = 12,
            .totalRefs = 31,
            .signatureOrDefChanged = true,
        },
    }};
    const files = [_]scorer.RawFile{.{
        .path = path,
        .churnTouches = 18,
        .highRiskPathCategory = .auth,
        .hasMatchingTestChange = false,
        .maxFanIn = 12,
        .changedSymbols = &symbols,
        .functions = &.{.{
            .name = "capture",
            .startLine = 40,
            .endLine = 96,
            .cyclomaticBefore = 4,
            .cyclomaticAfter = 11,
            .maxNestingBefore = 2,
            .maxNestingAfter = 5,
            .lineCountBefore = 30,
            .lineCountAfter = 57,
            .isPublic = true,
            .signatureChanged = true,
        }},
    }};

    var first_arena = std.heap.ArenaAllocator.init(allocator);
    defer first_arena.deinit();
    const signals = try scorer.scoreAndPromote(first_arena.allocator(), rawInputs(&files), .{});
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    const reasons = signals.files[0].riskReasons;
    try std.testing.expect(reasonPresent(reasons, "CC +7"));
    try std.testing.expect(reasonPresent(reasons, "Nesting 5"));
    try std.testing.expect(reasonPresent(reasons, "Public API changed"));
    try std.testing.expect(reasonPresent(reasons, "Hotspot (18 touches)"));
    try std.testing.expect(reasonPresent(reasons, "High-risk path (auth)"));
    try std.testing.expect(reasonPresent(reasons, "No test change"));
    try std.testing.expect(reasonPresent(reasons, "12 callers"));
    try std.testing.expectEqual(schema.RiskTier.high, signals.files[0].riskTier);

    const expected_ids = [_][]const u8{
        "sig:blast_radius:src/auth/LoginService.java:40:LoginService#capture",
        "sig:high_risk_path:src/auth/LoginService.java:auth",
        "sig:api_change:src/auth/LoginService.java:40:capture",
        "sig:complexity:src/auth/LoginService.java:40:capture",
        "sig:nesting:src/auth/LoginService.java:40:capture",
        "sig:hotspot:src/auth/LoginService.java:file",
        "sig:test_gap:src/auth/LoginService.java:test",
    };
    try std.testing.expectEqual(expected_ids.len, signals.items.len);
    for (expected_ids, signals.items) |expected, item| {
        try std.testing.expectEqualStrings(expected, item.id);
    }
    try std.testing.expectEqual(review_schema.FindingSeverity.critical, signals.items[0].severity);
    try std.testing.expectEqual(schema.SignalCategory.blast_radius, signals.items[0].category);
    try std.testing.expectEqual(@as(u32, 40), signals.items[0].anchor.?.startLine);
    try std.testing.expect(signals.items[1].anchor == null);
    try std.testing.expectEqual(@as(usize, 1), signals.files[0].changedSymbols.len);
    try std.testing.expectEqual(@as(u32, 12), signals.files[0].maxFanIn.?);

    var second_arena = std.heap.ArenaAllocator.init(allocator);
    defer second_arena.deinit();
    const rerun = try scorer.scoreAndPromote(second_arena.allocator(), rawInputs(&files), .{});
    try std.testing.expectEqual(signals.items.len, rerun.items.len);
    for (signals.items, rerun.items) |first, second| {
        try std.testing.expectEqualStrings(first.id, second.id);
        try std.testing.expectEqualStrings(first.title, second.title);
        try std.testing.expectEqual(first.severity, second.severity);
    }
    try std.testing.expectEqual(signals.files[0].riskScore, rerun.files[0].riskScore);
}

test "scorer threshold overrides change complexity promotion" {
    const allocator = std.testing.allocator;
    const files = [_]scorer.RawFile{.{
        .path = "src/Order.java",
        .functions = &.{.{
            .name = "capture",
            .startLine = 40,
            .endLine = 96,
            .cyclomaticBefore = 4,
            .cyclomaticAfter = 11,
        }},
    }};

    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), .{});
        try schema.validateSignals(&signals);
        try std.testing.expectEqual(@as(usize, 1), signals.items.len);
        try std.testing.expectEqual(schema.SignalCategory.complexity, signals.items[0].category);
        try std.testing.expectEqual(@as(u32, 1), signals.summary.complexitySpikes);
        try std.testing.expect(reasonPresent(signals.files[0].riskReasons, "CC +7"));
        try std.testing.expectEqual(@as(u32, 7), signals.files[0].riskScore);
        try std.testing.expectEqual(@as(i32, 7), signals.files[0].functions[0].cyclomaticDelta);
    }

    {
        var arena = std.heap.ArenaAllocator.init(allocator);
        defer arena.deinit();
        var config: config_mod.ReviewConfig = .{};
        config.thresholds.cyclomatic_delta = 10;
        const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), config);
        try schema.validateSignals(&signals);
        try std.testing.expectEqual(@as(usize, 0), signals.items.len);
        try std.testing.expectEqual(@as(u32, 0), signals.summary.complexitySpikes);
        try std.testing.expectEqual(@as(usize, 0), signals.files[0].riskReasons.len);
        try std.testing.expectEqual(@as(u32, 0), signals.files[0].riskScore);
        try std.testing.expectEqual(schema.RiskTier.low, signals.files[0].riskTier);
        try std.testing.expectEqual(@as(i32, 7), signals.files[0].functions[0].cyclomaticDelta);
    }
}

test "scorer keeps sub-threshold metrics on files without promoting cards" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const files = [_]scorer.RawFile{.{
        .path = "src/Quiet.java",
        .churnTouches = 3,
        .functions = &.{.{
            .name = "plain",
            .startLine = 1,
            .endLine = 20,
            .cyclomaticBefore = 3,
            .cyclomaticAfter = 6,
            .maxNestingBefore = 2,
            .maxNestingAfter = 3,
            .lineCountBefore = 12,
            .lineCountAfter = 19,
        }},
    }};
    const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), .{});
    try schema.validateSignals(&signals);

    try std.testing.expectEqual(@as(usize, 0), signals.items.len);
    try std.testing.expectEqual(@as(usize, 1), signals.files.len);
    try std.testing.expectEqual(@as(usize, 0), signals.files[0].riskReasons.len);
    try std.testing.expectEqual(@as(u32, 0), signals.files[0].riskScore);
    try std.testing.expectEqual(schema.RiskTier.low, signals.files[0].riskTier);
    try std.testing.expectEqual(@as(usize, 1), signals.files[0].functions.len);
    try std.testing.expectEqual(@as(i32, 3), signals.files[0].functions[0].cyclomaticDelta);
    try std.testing.expectEqual(@as(i32, 1), signals.files[0].functions[0].maxNestingDelta);
    try std.testing.expectEqual(@as(u32, 3), signals.files[0].churnTouches);
}

test "scorer assigns distinct stable ids to overloaded functions" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const files = [_]scorer.RawFile{.{
        .path = "src/Over.java",
        .functions = &.{
            .{
                .name = "run",
                .startLine = 10,
                .endLine = 30,
                .cyclomaticBefore = 2,
                .cyclomaticAfter = 10,
            },
            .{
                .name = "run",
                .startLine = 40,
                .endLine = 60,
                .cyclomaticBefore = 3,
                .cyclomaticAfter = 11,
            },
        },
    }};
    const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), .{});
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    try std.testing.expectEqual(@as(usize, 2), signals.items.len);
    try std.testing.expectEqualStrings("sig:complexity:src/Over.java:10:run", signals.items[0].id);
    try std.testing.expectEqualStrings("sig:complexity:src/Over.java:40:run", signals.items[1].id);
    try std.testing.expectEqual(@as(u32, 10), signals.items[0].anchor.?.startLine);
    try std.testing.expectEqual(@as(u32, 40), signals.items[1].anchor.?.startLine);

    var rerun_arena = std.heap.ArenaAllocator.init(allocator);
    defer rerun_arena.deinit();
    const rerun = try scorer.scoreAndPromote(rerun_arena.allocator(), rawInputs(&files), .{});
    try std.testing.expectEqual(signals.items.len, rerun.items.len);
    for (signals.items, rerun.items) |first, second| {
        try std.testing.expectEqualStrings(first.id, second.id);
    }
}

test "scorer rejects duplicate signal ids during validation" {
    const allocator = std.testing.allocator;
    const duplicate = [_]schema.SignalItem{
        .{
            .id = "sig:complexity:src/A.java:10:run",
            .category = .complexity,
            .severity = .warning,
            .title = "Cyclomatic complexity",
            .reason = "grown",
            .anchor = null,
            .relatedPaths = &.{"src/A.java"},
        },
        .{
            .id = "sig:complexity:src/A.java:10:run",
            .category = .complexity,
            .severity = .warning,
            .title = "Cyclomatic complexity",
            .reason = "grown",
            .anchor = null,
            .relatedPaths = &.{"src/A.java"},
        },
    };
    try std.testing.expectError(
        error.InvalidDocument,
        schema.validateUniqueIds(allocator, &duplicate),
    );
    try schema.validateUniqueIds(allocator, duplicate[0..1]);
}

test "scorer anchors escape hatches and weakened tests to exact new lines" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const files = [_]scorer.RawFile{.{
        .path = "src/Anchored.java",
        .escapeHatches = &.{
            .{ .line = 12, .kind = "unwrap" },
            .{ .line = 12, .kind = "unwrap" },
            .{ .line = 12, .kind = "panic" },
            .{ .line = 30, .kind = "expect" },
        },
        .weakenedTests = &.{
            .{ .line = 44, .kind = "assert_eq", .reason = "assertion removed" },
            .{ .line = 44, .kind = "skip", .reason = "test skipped" },
        },
    }};
    const signals = try scorer.scoreAndPromote(arena.allocator(), rawInputs(&files), .{});
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    var escape_items: usize = 0;
    var weakened_items: usize = 0;
    for (signals.items) |item| {
        if (item.category == .escape_hatch) {
            escape_items += 1;
            try std.testing.expectEqual(review_schema.AnchorSide.new, item.anchor.?.side);
            try std.testing.expectEqual(item.anchor.?.startLine, item.anchor.?.endLine);
        }
        if (item.category == .weakened_test) {
            weakened_items += 1;
            try std.testing.expectEqual(review_schema.AnchorSide.new, item.anchor.?.side);
            try std.testing.expectEqual(item.anchor.?.startLine, item.anchor.?.endLine);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), escape_items);
    try std.testing.expectEqual(@as(usize, 1), weakened_items);
    try std.testing.expectEqual(@as(u32, 3), signals.summary.escapeHatches);
    try std.testing.expectEqual(@as(u32, 2), signals.summary.weakenedTests);
    try std.testing.expectEqual(@as(u32, 3), signals.files[0].escapeHatchCount);

    try std.testing.expect(reasonContains(signals.files[0].riskReasons, "panic"));
    try std.testing.expect(reasonContains(signals.files[0].riskReasons, "unwrap"));
    try std.testing.expect(reasonContains(signals.files[0].riskReasons, "assert_eq"));

    for (signals.items) |item| {
        if (item.category == .escape_hatch and item.anchor.?.startLine == 12) {
            try std.testing.expect(std.mem.indexOf(u8, item.reason, "panic") != null);
            try std.testing.expect(std.mem.indexOf(u8, item.reason, "unwrap") != null);
        }
        if (item.category == .escape_hatch and item.anchor.?.startLine == 30) {
            try std.testing.expect(std.mem.indexOf(u8, item.reason, "expect") != null);
        }
        if (item.category == .weakened_test) {
            try std.testing.expectEqual(@as(u32, 44), item.anchor.?.startLine);
            try std.testing.expect(std.mem.indexOf(u8, item.reason, "assert_eq") != null);
            try std.testing.expect(std.mem.indexOf(u8, item.reason, "skip") != null);
        }
    }
}

test "scorer keeps only qualifying co-changes in the summary and items" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    const files = [_]scorer.RawFile{.{ .path = "src/A.java" }};
    const co_changes = [_]schema.MissingCoChange{
        .{
            .changedPath = "src/A.java",
            .expectedPath = "src/ATest.java",
            .confidencePct = 59,
            .coChangeCount = 2,
            .totalTouches = 10,
        },
        .{
            .changedPath = "src/A.java",
            .expectedPath = "src/AIT.java",
            .confidencePct = 72,
            .coChangeCount = 18,
            .totalTouches = 25,
        },
        .{
            .changedPath = "src/Other.java",
            .expectedPath = "src/OtherTest.java",
            .confidencePct = 80,
            .coChangeCount = 9,
            .totalTouches = 10,
        },
        .{
            .changedPath = "src/A.java",
            .expectedPath = "src/A2Test.java",
            .confidencePct = 65,
            .coChangeCount = 2,
            .totalTouches = 10,
        },
    };
    const signals = try scorer.scoreAndPromote(arena.allocator(), .{
        .files = &files,
        .missingCoChanges = &co_changes,
        .historyDays = default_history_days,
        .historyCommitCap = default_history_cap,
    }, .{});
    try schema.validateSignals(&signals);

    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
    try std.testing.expectEqualStrings(
        "src/AIT.java",
        signals.summary.missingCoChanges[0].expectedPath,
    );
    var items: usize = 0;
    for (signals.items) |item| {
        if (item.category == .missing_co_change) items += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), items);
    try std.testing.expectEqual(
        @as(u32, scorer.weight_missing_co_change),
        signals.files[0].riskScore,
    );
}

test "scorer releases caller-owned signals without an arena" {
    const allocator = std.testing.allocator;
    const path = "src/auth/LoginService.java";
    const symbols = [_]schema.FanInSymbol{.{
        .symbol = .{
            .symbolName = "LoginService#capture",
            .file = path,
            .line = 40,
            .callerFiles = 12,
            .totalRefs = 31,
            .signatureOrDefChanged = true,
        },
    }};
    const files = [_]scorer.RawFile{.{
        .path = path,
        .churnTouches = 18,
        .highRiskPathCategory = .auth,
        .hasMatchingTestChange = false,
        .maxFanIn = 12,
        .changedSymbols = &symbols,
        .escapeHatches = &.{.{ .line = 12, .kind = "unwrap" }},
        .weakenedTests = &.{.{ .line = 44, .kind = "skip", .reason = "test skipped" }},
        .functions = &.{.{
            .name = "capture",
            .startLine = 40,
            .endLine = 96,
            .cyclomaticBefore = 4,
            .cyclomaticAfter = 11,
            .maxNestingBefore = 2,
            .maxNestingAfter = 5,
            .lineCountBefore = 30,
            .lineCountAfter = 57,
            .isPublic = true,
            .signatureChanged = true,
        }},
    }};
    const co_changes = [_]schema.MissingCoChange{.{
        .changedPath = path,
        .expectedPath = "src/auth/LoginServiceTest.java",
        .confidencePct = 72,
        .coChangeCount = 18,
        .totalTouches = 25,
    }};
    var signals = try scorer.scoreAndPromote(allocator, .{
        .files = &files,
        .missingCoChanges = &co_changes,
        .historyDays = default_history_days,
        .historyCommitCap = default_history_cap,
    }, .{});
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);
    try std.testing.expect(signals.items.len > 0);
    try std.testing.expectEqual(schema.RiskTier.high, signals.files[0].riskTier);
    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
}

fn reviewDocumentWithItems(items: []const schema.SignalItem) review_schema.ReviewDocument {
    return .{
        .schemaVersion = 2,
        .id = "matcha-22222222",
        .title = "Review",
        .project = "matcha",
        .generatedAt = "2026-12-01T00:00:00Z",
        .source = .{
            .kind = .commit_range,
            .repoRoot = "/repo",
            .checkoutRoot = "/repo",
            .baseRef = "main",
            .baseSha = "1111111111111111111111111111111111111111",
            .headRef = "HEAD",
            .headSha = "2222222222222222222222222222222222222222",
            .commits = &.{},
        },
        .diff = .{ .rawPatch = "", .files = &.{} },
        .reviews = &.{},
        .signals = .{
            .summary = .{
                .highRiskFiles = 0,
                .mediumRiskFiles = 0,
                .lowRiskFiles = 0,
                .noiseFiles = 0,
                .complexitySpikes = 0,
                .missingCoChanges = &.{},
                .untestedFiles = 0,
                .weakenedTests = 0,
                .escapeHatches = 0,
                .highRiskPaths = 0,
                .historyAvailable = false,
                .historyDays = default_history_days,
                .historyCommitCap = default_history_cap,
            },
            .files = &.{},
            .items = items,
        },
    };
}

fn duplicateSignalItems() [2]schema.SignalItem {
    const item: schema.SignalItem = .{
        .id = "sig:complexity:src/A.java:10:run",
        .category = .complexity,
        .severity = .warning,
        .title = "Cyclomatic complexity",
        .reason = "grown",
        .anchor = null,
        .relatedPaths = &.{"src/A.java"},
    };
    return .{ item, item };
}

fn signalsWithItems(items: []const schema.SignalItem) schema.ReviewSignals {
    return .{
        .summary = .{
            .highRiskFiles = 0,
            .mediumRiskFiles = 0,
            .lowRiskFiles = 0,
            .noiseFiles = 0,
            .complexitySpikes = 0,
            .missingCoChanges = &.{},
            .untestedFiles = 0,
            .weakenedTests = 0,
            .escapeHatches = 0,
            .highRiskPaths = 0,
            .historyAvailable = false,
            .historyDays = default_history_days,
            .historyCommitCap = default_history_cap,
        },
        .files = &.{},
        .items = items,
    };
}

test "review schema rejects duplicate signal ids during serialization" {
    const allocator = std.testing.allocator;
    const duplicate = duplicateSignalItems();
    try std.testing.expectError(
        error.InvalidDocument,
        review_schema.serializeAlloc(allocator, reviewDocumentWithItems(&duplicate)),
    );
    const serialized = try review_schema.serializeAlloc(
        allocator,
        reviewDocumentWithItems(duplicate[0..1]),
    );
    defer allocator.free(serialized);
    try std.testing.expect(std.mem.indexOf(u8, serialized, "\"signals\"") != null);
}

test "signals validator rejects duplicate ids without an allocator" {
    const duplicate = duplicateSignalItems();
    var signals = signalsWithItems(&duplicate);
    try std.testing.expectError(error.InvalidDocument, schema.validateSignals(&signals));
    var unique = signalsWithItems(duplicate[0..1]);
    try schema.validateSignals(&unique);
}

const probe_symbol: schema.FanInSymbol = .{
    .symbol = .{
        .symbolName = "LoginService#capture",
        .file = "src/auth/LoginService.java",
        .line = 40,
        .callerFiles = 12,
        .totalRefs = 31,
        .signatureOrDefChanged = true,
    },
};
const probe_symbols = [2]schema.FanInSymbol{ probe_symbol, probe_symbol };
const probe_co_change: schema.MissingCoChange = .{
    .changedPath = "src/auth/LoginService.java",
    .expectedPath = "src/auth/LoginServiceTest.java",
    .confidencePct = 72,
    .coChangeCount = 18,
    .totalTouches = 25,
};
const probe_co_changes = [2]schema.MissingCoChange{ probe_co_change, probe_co_change };

fn dedupeProbeFiles() [1]scorer.RawFile {
    return .{.{
        .path = "src/auth/LoginService.java",
        .changedSymbols = &probe_symbols,
        .maxFanIn = 12,
    }};
}

fn dedupeProbeCoChanges() [2]schema.MissingCoChange {
    return probe_co_changes;
}

test "scorer deduplicates identical raw symbols and co-changes" {
    const allocator = std.testing.allocator;
    const files = dedupeProbeFiles();
    const co_changes = dedupeProbeCoChanges();
    var signals = try scorer.scoreAndPromote(allocator, .{
        .files = &files,
        .missingCoChanges = &co_changes,
        .historyDays = default_history_days,
        .historyCommitCap = default_history_cap,
    }, .{});
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(usize, 1), signals.files[0].changedSymbols.len);
    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
    try std.testing.expectEqual(@as(usize, 2), signals.items.len);
    try std.testing.expectEqual(@as(u32, 34), signals.files[0].riskScore);
}

fn scorerAllocationProbe(allocator: std.mem.Allocator) !void {
    const files = dedupeProbeFiles();
    const co_changes = dedupeProbeCoChanges();
    const escape_hatches = [2]scorer.EscapeHatch{
        .{ .line = 12, .kind = "unwrap" },
        .{ .line = 30, .kind = "expect" },
    };
    const weakened_tests = [2]scorer.WeakenedTest{
        .{ .line = 44, .kind = "assert_eq", .reason = "assertion removed" },
        .{ .line = 44, .kind = "skip", .reason = "test skipped" },
    };
    var probe = files;
    probe[0].escapeHatches = &escape_hatches;
    probe[0].weakenedTests = &weakened_tests;
    probe[0].highRiskPathCategory = .auth;
    probe[0].hasMatchingTestChange = false;
    probe[0].churnTouches = 18;
    probe[0].functions = &.{
        .{
            .name = "capture",
            .startLine = 40,
            .endLine = 96,
            .cyclomaticBefore = 4,
            .cyclomaticAfter = 11,
            .maxNestingBefore = 2,
            .maxNestingAfter = 5,
            .lineCountBefore = 30,
            .lineCountAfter = 57,
            .isPublic = true,
            .signatureChanged = true,
            .emptyCatchAdded = 1,
        },
    };
    var signals = try scorer.scoreAndPromote(allocator, .{
        .files = &probe,
        .missingCoChanges = &co_changes,
        .historyDays = default_history_days,
        .historyCommitCap = default_history_cap,
    }, .{});
    defer signals.deinit(allocator);
    try schema.validateSignals(&signals);
    try std.testing.expect(signals.items.len > 0);
}

test "scorer frees every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        scorerAllocationProbe,
        .{},
    );
}
