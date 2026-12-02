const std = @import("std");
const nav = @import("../../../src/nav/nav_index.zig");
const review_git = @import("../../../src/review/review_git.zig");
const review_schema = @import("../../../src/review/review_schema.zig");
const pipeline = @import("../../../src/review/signals/pipeline.zig");
const schema = @import("../../../src/review/signals/schema.zig");
const scip_fanin = @import("../../../src/review/signals/scip_fanin.zig");
const diff_heuristics = @import("../../../src/review/signals/diff_heuristics.zig");

const OccurrenceSpec = struct {
    file: u32,
    symbol: u32,
    line: u32,
    is_definition: bool = false,
};

fn buildSnapshot(
    allocator: std.mem.Allocator,
    paths: []const []const u8,
    symbols: []const nav.Symbol,
    specs: []const OccurrenceSpec,
) !nav.Snapshot {
    const counts = try allocator.alloc(u32, paths.len);
    defer allocator.free(counts);
    @memset(counts, 0);
    for (specs) |spec| {
        std.debug.assert(spec.file < paths.len);
        counts[spec.file] += 1;
    }
    const offsets = try allocator.alloc(u32, paths.len);
    defer allocator.free(offsets);
    var running: u32 = 0;
    for (counts, 0..) |count, index| {
        offsets[index] = running;
        running += count;
    }
    const occurrences = try allocator.alloc(nav.Occurrence, specs.len);
    defer allocator.free(occurrences);
    const files = try allocator.alloc(nav.FileInput, paths.len);
    defer allocator.free(files);
    for (paths, 0..) |path, index| {
        files[index] = .{
            .path = path,
            .occurrences = occurrences[offsets[index]..][0..counts[index]],
        };
    }
    const cursors = try allocator.alloc(u32, paths.len);
    defer allocator.free(cursors);
    @memcpy(cursors, offsets);
    for (specs) |spec| {
        const position = cursors[spec.file];
        cursors[spec.file] += 1;
        occurrences[position] = .{
            .range = .{
                .start_line = spec.line,
                .start_col = 4,
                .end_line = spec.line,
                .end_col = 12,
            },
            .symbol_id = spec.symbol,
            .is_definition = spec.is_definition,
        };
    }
    return nav.Snapshot.buildAlloc(allocator, files, symbols);
}

fn callerPathsAlloc(
    allocator: std.mem.Allocator,
    count: u32,
    prefix: []const u8,
) ![]const []const u8 {
    const paths = try allocator.alloc([]const u8, count);
    for (paths, 0..) |*path, index| {
        path.* = try std.fmt.allocPrint(allocator, "{s}{d:0>2}.java", .{ prefix, index });
    }
    return paths;
}

fn blastRadiusCount(items: []const schema.SignalItem) usize {
    var total: usize = 0;
    for (items) |item| {
        if (item.category == .blast_radius) total += 1;
    }
    return total;
}

fn findItem(items: []const schema.SignalItem, id: []const u8) ?schema.SignalItem {
    for (items) |item| {
        if (std.mem.eql(u8, item.id, id)) return item;
    }
    return null;
}

fn reasonPresent(reasons: []const []const u8, expected: []const u8) bool {
    for (reasons) |reason| {
        if (std.mem.eql(u8, reason, expected)) return true;
    }
    return false;
}

test "analyze counts distinct external caller files and total refs" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/Caller");
    const paths = try a.alloc([]const u8, 13);
    paths[0] = "src/OrderService.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = [_]nav.Symbol{.{
        .name = "OrderService.validate",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    const specs = try a.alloc(OccurrenceSpec, 15);
    specs[0] = .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true };
    specs[1] = .{ .file = 0, .symbol = 0, .line = 20 };
    specs[2] = .{ .file = 0, .symbol = 0, .line = 21 };
    for (specs[3..], 0..) |*spec, index| {
        spec.* = .{ .file = @intCast(index + 1), .symbol = 0, .line = 3 };
    }

    var head = try buildSnapshot(a, paths, &symbols, specs);
    defer head.deinit(a);

    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 3,
        .deletions = 1,
    }};
    const hunk_ranges = [_]scip_fanin.HunkRange{.{
        .path = "src/OrderService.java",
        .oldStart = 8,
        .oldCount = 4,
        .newStart = 8,
        .newCount = 4,
    }};

    var result = try scip_fanin.analyze(allocator, &head, null, &diff_files, &hunk_ranges, &.{});
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqualStrings("src/OrderService.java", result.files[0].path);
    try std.testing.expectEqual(@as(?u32, 12), result.files[0].maxFanIn);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].changedSymbols.len);
    const entry = result.files[0].changedSymbols[0];
    const symbol = entry.symbol;
    try std.testing.expectEqualStrings("OrderService.validate", symbol.symbolName);
    try std.testing.expectEqual(@as(u32, 12), symbol.callerFiles);
    try std.testing.expectEqual(@as(u32, 12), symbol.totalRefs);
    try std.testing.expectEqual(@as(u32, 10), symbol.line);
    try std.testing.expect(!symbol.signatureOrDefChanged);
}

test "analyze sorts changed symbols by fan-in and caps at ten" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 11, "src/Caller");
    const paths = try a.alloc([]const u8, 12);
    paths[0] = "src/Fan.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = try a.alloc(nav.Symbol, 12);
    for (symbols, 0..) |*symbol, index| {
        symbol.* = .{
            .name = try std.fmt.allocPrint(a, "Fan.hot{d:0>2}", .{index}),
            .hover_md = "",
            .external = false,
            .def_file = 0,
            .def_range = .{
                .start_line = @intCast(9 + index),
                .start_col = 4,
                .end_line = @intCast(9 + index),
                .end_col = 12,
            },
        };
    }

    var specs: std.ArrayList(OccurrenceSpec) = .empty;
    for (symbols, 0..) |_, symbol_index| {
        const line: u32 = @intCast(9 + symbol_index);
        try specs.append(a, .{ .file = 0, .symbol = @intCast(symbol_index), .line = line, .is_definition = true });
        for (0..symbol_index) |caller| {
            try specs.append(a, .{ .file = @intCast(caller + 1), .symbol = @intCast(symbol_index), .line = 2 });
        }
    }

    var head = try buildSnapshot(a, paths, symbols, specs.items);
    defer head.deinit(a);

    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/Fan.java",
        .newPath = "src/Fan.java",
        .status = .modified,
        .additions = 12,
        .deletions = 0,
    }};
    const hunk_ranges = [_]scip_fanin.HunkRange{.{
        .path = "src/Fan.java",
        .oldStart = 9,
        .oldCount = 13,
        .newStart = 9,
        .newCount = 13,
    }};

    var result = try scip_fanin.analyze(allocator, &head, null, &diff_files, &hunk_ranges, &.{});
    defer result.deinit(allocator);

    const changed = result.files[0].changedSymbols;
    try std.testing.expectEqual(@as(usize, 10), changed.len);
    try std.testing.expectEqual(@as(?u32, 11), result.files[0].maxFanIn);
    for (changed, 0..) |entry, index| {
        try std.testing.expectEqual(@as(u32, @intCast(11 - index)), entry.symbol.callerFiles);
        try std.testing.expectEqualStrings(
            try std.fmt.allocPrint(a, "Fan.hot{d:0>2}", .{11 - index}),
            entry.symbol.symbolName,
        );
    }
}

test "pipeline promotes critical for signature changes and warning for body-only edits" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/Caller");
    const paths = try a.alloc([]const u8, 13);
    paths[0] = "src/OrderService.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = [_]nav.Symbol{
        .{
            .name = "OrderService.alpha",
            .hover_md = "",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
        },
        .{
            .name = "OrderService.beta",
            .hover_md = "",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 19, .start_col = 4, .end_line = 19, .end_col = 12 },
        },
    };

    var specs: std.ArrayList(OccurrenceSpec) = .empty;
    try specs.append(a, .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true });
    try specs.append(a, .{ .file = 0, .symbol = 1, .line = 19, .is_definition = true });
    for (caller_paths, 0..) |_, index| {
        try specs.append(a, .{ .file = @intCast(index + 1), .symbol = 0, .line = 2 });
        try specs.append(a, .{ .file = @intCast(index + 1), .symbol = 1, .line = 4 });
    }

    var head = try buildSnapshot(a, paths, &symbols, specs.items);
    defer head.deinit(a);

    const patch = "diff --git a/src/OrderService.java b/src/OrderService.java\n" ++
        "--- a/src/OrderService.java\n" ++
        "+++ b/src/OrderService.java\n" ++
        "@@ -5,25 +5,25 @@\n" ++
        "     int keep;\n";
    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 1,
        .deletions = 1,
    }};

    var signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &diff_files },
        .config = .{},
        .history = .{},
        .head_nav = &head,
        .function_metrics = &.{.{
            .path = "src/OrderService.java",
            .functions = &.{.{
                .name = "alpha",
                .startLine = 10,
                .endLine = 18,
                .signatureChanged = true,
                .isPublic = true,
            }},
        }},
    });
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try schema.validateUniqueIds(allocator, signals.items);
    try std.testing.expectEqual(@as(?u32, 12), signals.files[0].maxFanIn);
    try std.testing.expectEqual(@as(usize, 2), signals.files[0].changedSymbols.len);
    try std.testing.expect(reasonPresent(signals.files[0].riskReasons, "12 callers"));

    const critical = findItem(signals.items, "sig:blast_radius:src/OrderService.java:10:OrderService.alpha") orelse return error.MissingItem;
    try std.testing.expectEqual(review_schema.FindingSeverity.critical, critical.severity);
    try std.testing.expect(critical.anchor != null);
    try std.testing.expectEqual(@as(u32, 10), critical.anchor.?.startLine);

    const warning = findItem(signals.items, "sig:blast_radius:src/OrderService.java:20:OrderService.beta") orelse return error.MissingItem;
    try std.testing.expectEqual(review_schema.FindingSeverity.warning, warning.severity);
    try std.testing.expectEqual(@as(usize, 2), blastRadiusCount(signals.items));
}

test "analyze reports renamed symbols with base snapshot callers" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/LegacyCaller");
    const base_paths = try a.alloc([]const u8, 13);
    base_paths[0] = "src/Legacy.java";
    @memcpy(base_paths[1..], caller_paths);

    const base_symbols = [_]nav.Symbol{.{
        .name = "Legacy.run",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    var base_specs: std.ArrayList(OccurrenceSpec) = .empty;
    try base_specs.append(a, .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true });
    for (caller_paths, 0..) |_, index| {
        try base_specs.append(a, .{ .file = @intCast(index + 1), .symbol = 0, .line = 3 });
    }
    var base = try buildSnapshot(a, base_paths, &base_symbols, base_specs.items);
    defer base.deinit(a);

    const head_paths = [_][]const u8{"src/Modern.java"};
    const head_symbols = [_]nav.Symbol{.{
        .name = "Modern.run",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    const head_specs = [_]OccurrenceSpec{
        .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true },
    };
    var head = try buildSnapshot(a, &head_paths, &head_symbols, &head_specs);
    defer head.deinit(a);

    const patch = "diff --git a/src/Legacy.java b/src/Modern.java\n" ++
        "similarity index 90%\n" ++
        "rename from src/Legacy.java\n" ++
        "rename to src/Modern.java\n" ++
        "--- a/src/Legacy.java\n" ++
        "+++ b/src/Modern.java\n" ++
        "@@ -8,5 +8,5 @@\n" ++
        "-    int run;\n";
    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/Legacy.java",
        .newPath = "src/Modern.java",
        .status = .renamed,
        .additions = 2,
        .deletions = 2,
    }};

    var result = try scip_fanin.analyze(
        allocator,
        &head,
        &base,
        &diff_files,
        &.{.{
            .path = "src/Modern.java",
            .oldStart = 8,
            .oldCount = 5,
            .newStart = 8,
            .newCount = 5,
        }},
        &.{},
    );
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqualStrings("src/Modern.java", result.files[0].path);
    try std.testing.expectEqual(@as(?u32, 12), result.files[0].maxFanIn);
    const changed = result.files[0].changedSymbols;
    try std.testing.expectEqual(@as(usize, 2), changed.len);
    try std.testing.expectEqualStrings("Legacy.run", changed[0].symbol.symbolName);
    try std.testing.expectEqualStrings("src/Legacy.java", changed[0].symbol.file);
    try std.testing.expectEqual(@as(u32, 12), changed[0].symbol.callerFiles);
    try std.testing.expect(changed[0].symbol.signatureOrDefChanged);
    try std.testing.expectEqual(review_schema.AnchorSide.old, changed[0].side);
    try std.testing.expectEqualStrings("Modern.run", changed[1].symbol.symbolName);
    try std.testing.expectEqual(@as(u32, 0), changed[1].symbol.callerFiles);
    try std.testing.expect(!changed[1].symbol.signatureOrDefChanged);
    try std.testing.expectEqual(review_schema.AnchorSide.new, changed[1].side);

    var signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &diff_files },
        .config = .{},
        .history = .{},
        .head_nav = &head,
        .base_nav = &base,
    });
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(usize, 1), blastRadiusCount(signals.items));
    const item = findItem(signals.items, "sig:blast_radius:src/Modern.java:10:Legacy.run") orelse return error.MissingItem;
    try std.testing.expectEqual(review_schema.FindingSeverity.critical, item.severity);
    try std.testing.expectEqualStrings("src/Legacy.java", item.anchor.?.file);
    try std.testing.expectEqual(review_schema.AnchorSide.old, item.anchor.?.side);
    try std.testing.expectEqual(@as(u32, 10), item.anchor.?.startLine);
}

test "analyze no-ops without snapshots and covers uncovered files with null fan-in" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 4,
        .deletions = 0,
    }};
    var result = try scip_fanin.analyze(allocator, null, null, &diff_files, &.{}, &.{});
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), result.files.len);

    const head_paths = [_][]const u8{"src/OrderService.java"};
    const head_symbols = [_]nav.Symbol{.{
        .name = "OrderService.validate",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    const head_specs = [_]OccurrenceSpec{
        .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true },
    };
    var head = try buildSnapshot(a, &head_paths, &head_symbols, &head_specs);
    defer head.deinit(a);

    const uncovered = [_]review_git.DiffFileSummary{
        .{
            .oldPath = "src/OrderService.java",
            .newPath = "src/OrderService.java",
            .status = .modified,
            .additions = 4,
            .deletions = 0,
        },
        .{
            .oldPath = "src/Unsupported.go",
            .newPath = "src/Unsupported.go",
            .status = .modified,
            .additions = 1,
            .deletions = 1,
        },
    };
    const hunk_ranges = [_]scip_fanin.HunkRange{
        .{
            .path = "src/OrderService.java",
            .oldStart = 8,
            .oldCount = 4,
            .newStart = 8,
            .newCount = 4,
        },
        .{
            .path = "src/Unsupported.go",
            .oldStart = 1,
            .oldCount = 4,
            .newStart = 1,
            .newCount = 4,
        },
    };
    var covered = try scip_fanin.analyze(allocator, &head, null, &uncovered, &hunk_ranges, &.{});
    defer covered.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), covered.files.len);
    try std.testing.expectEqual(@as(?u32, 0), covered.files[0].maxFanIn);
    try std.testing.expectEqual(@as(?u32, null), covered.files[1].maxFanIn);
    try std.testing.expectEqual(@as(usize, 0), covered.files[1].changedSymbols.len);

    var signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = "", .files = &diff_files },
        .config = .{},
        .history = .{},
    });
    defer signals.deinit(allocator);
    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(?u32, null), signals.files[0].maxFanIn);
    try std.testing.expectEqual(@as(usize, 0), signals.files[0].changedSymbols.len);
    try std.testing.expectEqual(@as(usize, 0), blastRadiusCount(signals.items));
}

test "analyze ignores definitions outside changed hunks and duplicate symbols" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/Caller");
    const paths = try a.alloc([]const u8, 13);
    paths[0] = "src/OrderService.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = [_]nav.Symbol{
        .{
            .name = "OrderService.untouched",
            .hover_md = "",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
        },
        .{
            .name = "OrderService.duplicate",
            .hover_md = "",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 59, .start_col = 4, .end_line = 59, .end_col = 12 },
        },
    };
    var specs: std.ArrayList(OccurrenceSpec) = .empty;
    try specs.append(a, .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true });
    try specs.append(a, .{ .file = 0, .symbol = 1, .line = 59, .is_definition = true });
    try specs.append(a, .{ .file = 0, .symbol = 1, .line = 59, .is_definition = true });
    for (caller_paths, 0..) |_, index| {
        try specs.append(a, .{ .file = @intCast(index + 1), .symbol = 0, .line = 2 });
        try specs.append(a, .{ .file = @intCast(index + 1), .symbol = 1, .line = 5 });
    }

    var head = try buildSnapshot(a, paths, &symbols, specs.items);
    defer head.deinit(a);

    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 4,
        .deletions = 0,
    }};
    const hunk_ranges = [_]scip_fanin.HunkRange{.{
        .path = "src/OrderService.java",
        .oldStart = 58,
        .oldCount = 4,
        .newStart = 58,
        .newCount = 4,
    }};

    var result = try scip_fanin.analyze(allocator, &head, null, &diff_files, &hunk_ranges, &.{});
    defer result.deinit(allocator);

    const changed = result.files[0].changedSymbols;
    try std.testing.expectEqual(@as(usize, 1), changed.len);
    try std.testing.expectEqualStrings("OrderService.duplicate", changed[0].symbol.symbolName);
    try std.testing.expectEqual(@as(u32, 60), changed[0].symbol.line);
    try std.testing.expectEqual(@as(u32, 12), changed[0].symbol.callerFiles);
    try std.testing.expectEqual(@as(u32, 12), changed[0].symbol.totalRefs);
}

test "pipeline emits deterministic blast radius ids and ordering" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/Caller");
    const paths = try a.alloc([]const u8, 13);
    paths[0] = "src/OrderService.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = [_]nav.Symbol{.{
        .name = "OrderService.validate",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    var specs: std.ArrayList(OccurrenceSpec) = .empty;
    try specs.append(a, .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true });
    for (caller_paths, 0..) |_, index| {
        try specs.append(a, .{ .file = @intCast(index + 1), .symbol = 0, .line = 2 });
    }
    var head = try buildSnapshot(a, paths, &symbols, specs.items);
    defer head.deinit(a);

    const patch = "diff --git a/src/OrderService.java b/src/OrderService.java\n" ++
        "--- a/src/OrderService.java\n" ++
        "+++ b/src/OrderService.java\n" ++
        "@@ -8,4 +8,4 @@\n" ++
        "-    int validate;\n" ++
        "+    int validate2;\n";
    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 1,
        .deletions = 1,
    }};

    var first = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &diff_files },
        .config = .{},
        .history = .{},
        .head_nav = &head,
    });
    defer first.deinit(allocator);
    var second = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &diff_files },
        .config = .{},
        .history = .{},
        .head_nav = &head,
    });
    defer second.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), blastRadiusCount(first.items));
    try std.testing.expectEqual(blastRadiusCount(first.items), blastRadiusCount(second.items));
    try std.testing.expectEqualStrings(first.items[0].id, second.items[0].id);
    try std.testing.expectEqualStrings(
        "sig:blast_radius:src/OrderService.java:10:OrderService.validate",
        first.items[0].id,
    );
    try std.testing.expectEqual(review_schema.FindingSeverity.warning, first.items[0].severity);
    try std.testing.expectEqual(@as(usize, 1), first.files[0].changedSymbols.len);
    try std.testing.expectEqual(@as(u32, 12), first.files[0].changedSymbols[0].callerFiles);
    try std.testing.expectEqual(review_schema.AnchorSide.new, first.items[0].anchor.?.side);
}

test "pipeline finds high fan-in symbols past lookalike header content" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/Caller");
    const paths = try a.alloc([]const u8, 13);
    paths[0] = "src/OrderService.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = [_]nav.Symbol{.{
        .name = "OrderService.validate",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 29, .start_col = 4, .end_line = 29, .end_col = 12 },
    }};
    const specs = try a.alloc(OccurrenceSpec, 13);
    specs[0] = .{ .file = 0, .symbol = 0, .line = 29, .is_definition = true };
    for (specs[1..], 0..) |*spec, index| {
        spec.* = .{ .file = @intCast(index + 1), .symbol = 0, .line = 3 };
    }

    var head = try buildSnapshot(a, paths, &symbols, specs);
    defer head.deinit(a);

    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 2,
        .deletions = 2,
    }};
    const patch = "diff --git a/src/OrderService.java b/src/OrderService.java\n" ++
        "--- a/src/OrderService.java\n" ++
        "+++ b/src/OrderService.java\n" ++
        "@@ -4,3 +4,3 @@\n" ++
        "--- legacy separator note\n" ++
        "+++ src/Caller01.java\n" ++
        " keep\n" ++
        "@@ -28,3 +28,3 @@\n" ++
        "-    int validate;\n" ++
        "+    int validate;\n" ++
        " keep\n";

    var signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &diff_files },
        .config = .{},
        .history = .{},
        .head_nav = &head,
    });
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(?u32, 12), signals.files[0].maxFanIn);
    try std.testing.expect(reasonPresent(signals.files[0].riskReasons, "12 callers"));
    try std.testing.expectEqual(@as(usize, 1), blastRadiusCount(signals.items));
    const item = findItem(signals.items, "sig:blast_radius:src/OrderService.java:30:OrderService.validate") orelse
        return error.MissingItem;
    try std.testing.expectEqual(review_schema.FindingSeverity.warning, item.severity);
    try std.testing.expectEqualStrings("src/OrderService.java", item.anchor.?.file);
    try std.testing.expectEqual(@as(u32, 30), item.anchor.?.startLine);
}

test "analyze anchors deleted base symbols to the old side" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const caller_paths = try callerPathsAlloc(a, 12, "src/Caller");
    const paths = try a.alloc([]const u8, 13);
    paths[0] = "src/Del.java";
    @memcpy(paths[1..], caller_paths);

    const symbols = [_]nav.Symbol{.{
        .name = "Del.gone",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    const specs = try a.alloc(OccurrenceSpec, 13);
    specs[0] = .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true };
    for (specs[1..], 0..) |*spec, index| {
        spec.* = .{ .file = @intCast(index + 1), .symbol = 0, .line = 3 };
    }

    var base = try buildSnapshot(a, paths, &symbols, specs);
    defer base.deinit(a);

    var diff_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/Del.java",
        .newPath = "",
        .status = .deleted,
        .additions = 0,
        .deletions = 3,
    }};
    const patch = "diff --git a/src/Del.java b/src/Del.java\n" ++
        "deleted file mode 100644\n" ++
        "--- a/src/Del.java\n" ++
        "+++ /dev/null\n" ++
        "@@ -8,4 +0,0 @@\n" ++
        "-    void gone() {\n" ++
        "-    }\n";

    const ranges = try diff_heuristics.hunkRangesAlloc(allocator, .{
        .rawPatch = patch,
        .files = &diff_files,
    });
    defer if (ranges.len > 0) allocator.free(ranges);
    try std.testing.expectEqual(@as(usize, 1), ranges.len);
    try std.testing.expectEqualStrings("src/Del.java", ranges[0].path);
    try std.testing.expectEqual(@as(u32, 0), ranges[0].newCount);

    var result = try scip_fanin.analyze(allocator, null, &base, &diff_files, ranges, &.{});
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqual(@as(?u32, 12), result.files[0].maxFanIn);
    try std.testing.expectEqual(@as(usize, 1), result.files[0].changedSymbols.len);
    const entry = result.files[0].changedSymbols[0];
    try std.testing.expectEqualStrings("Del.gone", entry.symbol.symbolName);
    try std.testing.expectEqualStrings("src/Del.java", entry.symbol.file);
    try std.testing.expectEqual(@as(u32, 10), entry.symbol.line);
    try std.testing.expectEqual(@as(u32, 12), entry.symbol.callerFiles);
    try std.testing.expectEqual(review_schema.AnchorSide.old, entry.side);

    var signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-fanin-repo",
        .checkout_root = "/tmp/matcha-fanin-repo",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &diff_files },
        .config = .{},
        .history = .{},
        .base_nav = &base,
    });
    defer signals.deinit(allocator);

    try schema.validateSignals(&signals);
    try std.testing.expectEqual(@as(usize, 1), blastRadiusCount(signals.items));
    const item = findItem(signals.items, "sig:blast_radius:src/Del.java:10:Del.gone") orelse
        return error.MissingItem;
    try std.testing.expectEqual(review_schema.FindingSeverity.critical, item.severity);
    try std.testing.expectEqualStrings("src/Del.java", item.anchor.?.file);
    try std.testing.expectEqual(review_schema.AnchorSide.old, item.anchor.?.side);
    try std.testing.expectEqual(@as(u32, 10), item.anchor.?.startLine);
}

test "analyze frees every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(
        std.testing.allocator,
        fanInAllocationProbe,
        .{},
    );
}

fn fanInAllocationProbe(allocator: std.mem.Allocator) !void {
    const header = "diff --git a/src/OrderService.java b/src/OrderService.java\n" ++
        "--- a/src/OrderService.java\n" ++
        "+++ b/src/OrderService.java\n" ++
        "@@ -8,4 +8,4 @@\n";
    var probe_files = [_]review_git.DiffFileSummary{.{
        .oldPath = "src/OrderService.java",
        .newPath = "src/OrderService.java",
        .status = .modified,
        .additions = 1,
        .deletions = 1,
    }};
    const document: review_git.DiffDocument = .{
        .rawPatch = header,
        .files = &probe_files,
    };
    const paths = [_][]const u8{ "src/OrderService.java", "src/Caller.java" };
    const symbols = [_]nav.Symbol{.{
        .name = "OrderService.validate",
        .hover_md = "",
        .external = false,
        .def_file = 0,
        .def_range = .{ .start_line = 9, .start_col = 4, .end_line = 9, .end_col = 12 },
    }};
    const specs = [_]OccurrenceSpec{
        .{ .file = 0, .symbol = 0, .line = 9, .is_definition = true },
        .{ .file = 1, .symbol = 0, .line = 2 },
    };
    var snapshot = try buildSnapshot(allocator, &paths, &symbols, &specs);
    defer snapshot.deinit(allocator);

    const hunk_ranges = try diff_heuristics.hunkRangesAlloc(allocator, document);
    defer if (hunk_ranges.len > 0) allocator.free(hunk_ranges);
    const deltas = [_]scip_fanin.FunctionDelta{.{
        .path = "src/OrderService.java",
        .startLine = 10,
        .endLine = 18,
        .signatureChanged = true,
    }};
    var result = try scip_fanin.analyze(allocator, &snapshot, null, document.files, hunk_ranges, &deltas);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 1), result.files.len);
    try std.testing.expectEqual(@as(?u32, 1), result.files[0].maxFanIn);
    try std.testing.expect(result.files[0].changedSymbols[0].symbol.signatureOrDefChanged);
}
