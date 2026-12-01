const std = @import("std");
const pipeline = @import("../../../src/review/signals/pipeline.zig");
const scorer = @import("../../../src/review/signals/scorer.zig");
const schema = @import("../../../src/review/signals/schema.zig");
const review_git = @import("../../../src/review/review_git.zig");
const review_schema = @import("../../../src/review/review_schema.zig");

fn baseRequest(diff: review_git.DiffDocument) pipeline.Request {
    return .{
        .repo_root = "/tmp/matcha-signals-repo",
        .checkout_root = "/tmp/matcha-signals-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = diff,
        .config = .{},
        .history = .{},
    };
}

fn reasonPresent(reasons: []const []const u8, expected: []const u8) bool {
    for (reasons) |reason| {
        if (std.mem.eql(u8, reason, expected)) return true;
    }
    return false;
}

const PipelineGit = struct {
    log: []const u8 = "",
    calls: u32 = 0,
};

fn pipelineGitRun(
    context: ?*anyopaque,
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    cwd: []const u8,
    limit: usize,
) anyerror![]u8 {
    _ = io;
    _ = limit;
    std.debug.assert(cwd.len > 0);
    const fake: *PipelineGit = @ptrCast(@alignCast(context.?));
    fake.calls +|= 1;
    if (std.mem.eql(u8, argv[1], "rev-parse")) return allocator.dupe(u8, "false\n");
    std.debug.assert(std.mem.eql(u8, argv[1], "log"));
    return allocator.dupe(u8, fake.log);
}

test "pipeline computes git history churn and missing co-changes when unset" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/A.java",
        .newPath = "src/A.java",
        .status = .modified,
        .additions = 5,
        .deletions = 2,
    }};
    const log = "\x1e\nsrc/A.java\nsrc/ATest.java\n" ++
        "\x1e\nsrc/A.java\nsrc/ATest.java\n" ++
        "\x1e\nsrc/A.java\nsrc/ATest.java\n" ++
        "\x1e\nsrc/Other.java\n";
    var fake: PipelineGit = .{ .log = log };
    var request = baseRequest(.{ .rawPatch = "", .files = &files });
    request.history = null;
    request.config.thresholds.hotspot_touches = 2;
    request.git_runner = .{ .context = @ptrCast(&fake), .runFn = pipelineGitRun };

    var signals = try pipeline.analyze(a, std.testing.io, request);
    defer signals.deinit(a);
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    try std.testing.expectEqual(@as(u32, 2), fake.calls);
    try std.testing.expect(signals.summary.historyAvailable);
    try std.testing.expectEqual(@as(u32, 365), signals.summary.historyDays);
    try std.testing.expectEqual(@as(u32, 2000), signals.summary.historyCommitCap);
    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
    try std.testing.expectEqual(@as(u32, 3), signals.files[0].churnTouches);
    try std.testing.expect(signals.files[0].isHotspot);
    try std.testing.expect(reasonPresent(signals.files[0].riskReasons, "Hotspot (3 touches)"));
    try std.testing.expect(reasonPresent(
        signals.files[0].riskReasons,
        "Missing co-change (src/ATest.java)",
    ));

    var hotspots: usize = 0;
    var co_change_items: usize = 0;
    for (signals.items) |item| {
        if (item.category == .hotspot) hotspots += 1;
        if (item.category == .missing_co_change) co_change_items += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), hotspots);
    try std.testing.expectEqual(@as(usize, 1), co_change_items);
}

test "pipeline scores diff summaries without history or snapshots" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "src/App.java",
            .newPath = "src/App.java",
            .status = .modified,
            .additions = 4,
            .deletions = 1,
        },
        .{
            .oldPath = "",
            .newPath = "package.json",
            .status = .added,
            .additions = 9,
            .deletions = 0,
        },
        .{
            .oldPath = "src/Legacy.java",
            .newPath = "",
            .status = .deleted,
            .additions = 0,
            .deletions = 30,
        },
    };
    const diff: review_git.DiffDocument = .{
        .rawPatch = "diff --git a/src/App.java b/src/App.java\n",
        .files = &files,
    };
    const signals = try pipeline.analyze(a, std.testing.io, baseRequest(diff));
    try schema.validateSignals(&signals);

    try std.testing.expectEqual(@as(usize, 3), signals.files.len);
    try std.testing.expectEqualStrings("src/App.java", signals.files[0].path);
    try std.testing.expectEqualStrings("package.json", signals.files[1].path);
    try std.testing.expectEqualStrings("src/Legacy.java", signals.files[2].path);
    for (signals.files) |file| {
        try std.testing.expectEqual(schema.RiskTier.low, file.riskTier);
        try std.testing.expectEqual(@as(usize, 0), file.functions.len);
        try std.testing.expectEqual(@as(usize, 0), file.changedSymbols.len);
    }
    try std.testing.expectEqual(@as(u32, 8), signals.files[0].riskScore);
    try std.testing.expectEqual(@as(usize, 1), signals.files[0].riskReasons.len);
    try std.testing.expectEqualStrings("No test change", signals.files[0].riskReasons[0]);
    try std.testing.expectEqual(false, signals.files[0].hasMatchingTestChange.?);
    try std.testing.expectEqual(@as(u32, 20), signals.files[1].riskScore);
    const config_category = signals.files[1].highRiskPathCategory;
    try std.testing.expectEqual(schema.HighRiskPathKind.config, config_category.?);
    try std.testing.expectEqual(@as(?bool, null), signals.files[1].hasMatchingTestChange);
    try std.testing.expectEqual(@as(u32, 0), signals.files[2].riskScore);
    try std.testing.expectEqual(@as(usize, 0), signals.files[2].riskReasons.len);
    try std.testing.expectEqual(@as(?bool, null), signals.files[2].hasMatchingTestChange);
    try std.testing.expectEqual(@as(usize, 2), signals.items.len);
    try std.testing.expectEqual(@as(u32, 3), signals.summary.lowRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.noiseFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.untestedFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.highRiskPaths);
    try std.testing.expect(!signals.summary.historyAvailable);
    try std.testing.expectEqual(@as(u32, 365), signals.summary.historyDays);
    try std.testing.expectEqual(@as(u32, 2000), signals.summary.historyCommitCap);
    try std.testing.expectEqual(@as(usize, 0), signals.summary.missingCoChanges.len);
}

test "pipeline merges history heuristics and function metrics into signals" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "src/App.java",
            .newPath = "src/App.java",
            .status = .modified,
            .additions = 20,
            .deletions = 6,
        },
        .{
            .oldPath = "",
            .newPath = "assets/generated/client.js",
            .status = .added,
            .additions = 4,
            .deletions = 0,
        },
    };
    const churn = [_]pipeline.ChurnEntry{
        .{ .path = "src/App.java", .touches = 18, .isHotspot = true },
        .{ .path = "assets/generated/client.js", .touches = 40, .isHotspot = true },
    };
    const co_changes = [_]schema.MissingCoChange{.{
        .changedPath = "src/App.java",
        .expectedPath = "src/AppTest.java",
        .confidencePct = 72,
        .coChangeCount = 18,
        .totalTouches = 25,
    }};
    const heuristics = [_]pipeline.FileHeuristic{
        .{ .path = "src/App.java", .highRiskPathCategory = .auth, .hasMatchingTestChange = false },
        .{ .path = "assets/generated/client.js", .noiseKind = .generated },
    };
    const functions = [_]scorer.RawFunction{.{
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
    }};
    const metrics = [_]pipeline.FunctionMetrics{.{
        .path = "src/App.java",
        .functions = &functions,
    }};

    var request = baseRequest(.{ .rawPatch = "", .files = &files });
    request.history = .{ .available = true, .churn = &churn, .missing_co_changes = &co_changes };
    request.heuristics = &heuristics;
    request.function_metrics = &metrics;

    const signals = try pipeline.analyze(a, std.testing.io, request);
    try schema.validateSignals(&signals);

    try std.testing.expectEqual(@as(usize, 2), signals.files.len);
    const app = signals.files[0];
    try std.testing.expectEqual(@as(u32, 18), app.churnTouches);
    try std.testing.expect(app.isHotspot);
    try std.testing.expectEqual(schema.HighRiskPathKind.auth, app.highRiskPathCategory.?);
    try std.testing.expectEqual(false, app.hasMatchingTestChange.?);
    try std.testing.expectEqual(@as(usize, 1), app.functions.len);
    try std.testing.expect(reasonPresent(app.riskReasons, "Hotspot (18 touches)"));
    try std.testing.expect(reasonPresent(app.riskReasons, "High-risk path (auth)"));
    try std.testing.expect(reasonPresent(app.riskReasons, "No test change"));
    try std.testing.expect(reasonPresent(app.riskReasons, "Missing co-change (src/AppTest.java)"));
    try std.testing.expect(reasonPresent(app.riskReasons, "CC +7"));
    try std.testing.expectEqual(schema.RiskTier.high, app.riskTier);

    const generated = signals.files[1];
    try std.testing.expectEqual(schema.RiskTier.noise, generated.riskTier);
    try std.testing.expectEqual(@as(u32, 0), generated.riskScore);
    try std.testing.expectEqual(@as(usize, 0), generated.riskReasons.len);

    try std.testing.expect(signals.items.len > 0);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.highRiskFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.noiseFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.highRiskPaths);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.untestedFiles);
    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
    try std.testing.expect(signals.summary.historyAvailable);
}

test "pipeline handles an empty diff and missing snapshots" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const signals = try pipeline.analyze(
        a,
        std.testing.io,
        baseRequest(.{ .rawPatch = "", .files = &.{} }),
    );
    try schema.validateSignals(&signals);

    try std.testing.expectEqual(@as(usize, 0), signals.files.len);
    try std.testing.expectEqual(@as(usize, 0), signals.items.len);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.lowRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.highRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.noiseFiles);
    try std.testing.expectEqual(@as(usize, 0), signals.summary.missingCoChanges.len);
}

test "pipeline anchors heuristic escape hatches and weakened tests" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "src/Anchored.java",
            .newPath = "src/Anchored.java",
            .status = .modified,
            .additions = 8,
            .deletions = 2,
        },
    };
    const heuristics = [_]pipeline.FileHeuristic{.{
        .path = "src/Anchored.java",
        .escapeHatches = &.{
            .{ .line = 12, .kind = "unwrap" },
            .{ .line = 30, .kind = "expect" },
        },
        .weakenedTests = &.{
            .{ .line = 44, .kind = "assert_eq", .reason = "assertion removed" },
            .{ .line = 44, .kind = "skip", .reason = "test skipped" },
        },
    }};
    var request = baseRequest(.{ .rawPatch = "", .files = &files });
    request.heuristics = &heuristics;

    const signals = try pipeline.analyze(a, std.testing.io, request);
    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);

    var escape_lines: [2]u32 = undefined;
    var escape_count: usize = 0;
    var weakened_count: usize = 0;
    for (signals.items) |item| {
        if (item.category == .escape_hatch) {
            try std.testing.expect(item.anchor != null);
            try std.testing.expectEqual(review_schema.AnchorSide.new, item.anchor.?.side);
            try std.testing.expectEqual(item.anchor.?.startLine, item.anchor.?.endLine);
            escape_lines[escape_count] = item.anchor.?.startLine;
            escape_count += 1;
        }
        if (item.category == .weakened_test) {
            weakened_count += 1;
            try std.testing.expectEqual(@as(u32, 44), item.anchor.?.startLine);
        }
    }
    try std.testing.expectEqual(@as(usize, 2), escape_count);
    try std.testing.expectEqual(@as(u32, 12), escape_lines[0]);
    try std.testing.expectEqual(@as(u32, 30), escape_lines[1]);
    try std.testing.expectEqual(@as(usize, 1), weakened_count);
    try std.testing.expectEqual(@as(u32, 2), signals.summary.escapeHatches);
    try std.testing.expectEqual(@as(u32, 2), signals.summary.weakenedTests);
    try std.testing.expectEqual(@as(u32, 2), signals.files[0].escapeHatchCount);
}

test "pipeline releases caller-owned signals without an arena" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "src/App.java",
            .newPath = "src/App.java",
            .status = .modified,
            .additions = 12,
            .deletions = 3,
        },
        .{
            .oldPath = "",
            .newPath = "assets/generated/client.js",
            .status = .added,
            .additions = 4,
            .deletions = 0,
        },
    };
    const heuristics = [_]pipeline.FileHeuristic{
        .{
            .path = "src/App.java",
            .highRiskPathCategory = .auth,
            .hasMatchingTestChange = false,
            .escapeHatches = &.{.{ .line = 12, .kind = "unwrap" }},
            .weakenedTests = &.{.{ .line = 44, .kind = "skip", .reason = "test skipped" }},
        },
        .{ .path = "assets/generated/client.js", .noiseKind = .generated },
    };
    const functions = [_]scorer.RawFunction{.{
        .name = "capture",
        .startLine = 40,
        .endLine = 96,
        .cyclomaticBefore = 4,
        .cyclomaticAfter = 11,
        .maxNestingBefore = 2,
        .maxNestingAfter = 5,
        .isPublic = true,
        .signatureChanged = true,
        .emptyCatchAdded = 1,
    }};
    const metrics = [_]pipeline.FunctionMetrics{.{
        .path = "src/App.java",
        .functions = &functions,
    }};
    var request = baseRequest(.{ .rawPatch = "", .files = &files });
    request.heuristics = &heuristics;
    request.function_metrics = &metrics;

    var signals = try pipeline.analyze(allocator, std.testing.io, request);
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);
    try std.testing.expectEqual(@as(usize, 2), signals.files.len);
    try std.testing.expect(signals.items.len > 0);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.noiseFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.highRiskFiles);
}

fn pipelineAllocationProbe(allocator: std.mem.Allocator) !void {
    var files = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "src/App.java",
            .newPath = "src/App.java",
            .status = .modified,
            .additions = 12,
            .deletions = 3,
        },
        .{
            .oldPath = "",
            .newPath = "assets/generated/client.js",
            .status = .added,
            .additions = 4,
            .deletions = 0,
        },
    };
    const churn = [_]pipeline.ChurnEntry{.{
        .path = "src/App.java",
        .touches = 18,
        .isHotspot = true,
    }};
    const co_change: schema.MissingCoChange = .{
        .changedPath = "src/App.java",
        .expectedPath = "src/AppTest.java",
        .confidencePct = 72,
        .coChangeCount = 18,
        .totalTouches = 25,
    };
    const co_changes = [2]schema.MissingCoChange{ co_change, co_change };
    const escape_hatches = [2]scorer.EscapeHatch{
        .{ .line = 12, .kind = "unwrap" },
        .{ .line = 30, .kind = "expect" },
    };
    const weakened_tests = [2]scorer.WeakenedTest{
        .{ .line = 44, .kind = "assert_eq", .reason = "assertion removed" },
        .{ .line = 44, .kind = "skip", .reason = "test skipped" },
    };
    const heuristics = [_]pipeline.FileHeuristic{
        .{
            .path = "src/App.java",
            .highRiskPathCategory = .auth,
            .hasMatchingTestChange = false,
            .escapeHatches = &escape_hatches,
            .weakenedTests = &weakened_tests,
        },
        .{ .path = "assets/generated/client.js", .noiseKind = .generated },
    };
    const functions = [_]scorer.RawFunction{
        .{
            .name = "capture",
            .startLine = 40,
            .endLine = 96,
            .cyclomaticBefore = 4,
            .cyclomaticAfter = 11,
            .maxNestingBefore = 2,
            .maxNestingAfter = 5,
            .isPublic = true,
            .signatureChanged = true,
            .emptyCatchAdded = 1,
        },
        .{
            .name = "release",
            .startLine = 110,
            .endLine = 150,
            .lineCountBefore = 20,
            .lineCountAfter = 41,
            .maxNestingBefore = 1,
            .maxNestingAfter = 3,
            .cyclomaticBefore = 2,
            .cyclomaticAfter = 6,
        },
    };
    const metrics = [_]pipeline.FunctionMetrics{.{
        .path = "src/App.java",
        .functions = &functions,
    }};
    var request = baseRequest(.{ .rawPatch = "", .files = &files });
    request.history = .{
        .available = true,
        .churn = &churn,
        .missing_co_changes = &co_changes,
    };
    request.heuristics = &heuristics;
    request.function_metrics = &metrics;

    var signals = try pipeline.analyze(allocator, std.testing.io, request);
    defer signals.deinit(allocator);
    try schema.validateSignals(&signals);
    try std.testing.expect(signals.items.len > 0);
    try std.testing.expectEqual(@as(usize, 1), signals.summary.missingCoChanges.len);
}

test "pipeline frees every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        pipelineAllocationProbe,
        .{},
    );
}
