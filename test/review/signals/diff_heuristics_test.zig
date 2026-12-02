const std = @import("std");
const diff_heuristics = @import("../../../src/review/signals/diff_heuristics.zig");
const pipeline = @import("../../../src/review/signals/pipeline.zig");
const schema = @import("../../../src/review/signals/schema.zig");
const scorer = @import("../../../src/review/signals/scorer.zig");
const review_git = @import("../../../src/review/review_git.zig");
const review_schema = @import("../../../src/review/review_schema.zig");

fn file(
    old_path: []const u8,
    new_path: []const u8,
    status: review_git.FileStatus,
    additions: u64,
    deletions: u64,
) review_git.DiffFileSummary {
    return .{
        .oldPath = old_path,
        .newPath = new_path,
        .status = status,
        .additions = additions,
        .deletions = deletions,
    };
}

fn analysisFor(
    files: []const diff_heuristics.FileAnalysis,
    path: []const u8,
) !diff_heuristics.FileAnalysis {
    for (files) |entry| {
        if (std.mem.eql(u8, entry.path, path)) return entry;
    }
    return error.MissingFile;
}

fn escapeFor(entries: []const scorer.EscapeHatch, line: u32) ?[]const u8 {
    for (entries) |entry| {
        if (entry.line == line) return entry.kind;
    }
    return null;
}

fn expectEscape(entries: []const scorer.EscapeHatch, line: u32, kind: []const u8) !void {
    const actual = escapeFor(entries, line);
    try std.testing.expect(actual != null);
    try std.testing.expectEqualStrings(kind, actual.?);
}

fn expectNoEscape(entries: []const scorer.EscapeHatch, line: u32) !void {
    try std.testing.expectEqual(@as(?[]const u8, null), escapeFor(entries, line));
}

fn weakenedAt(entries: []const scorer.WeakenedTest, line: u32) ?[]const u8 {
    for (entries) |entry| {
        if (entry.line == line) return entry.kind;
    }
    return null;
}

fn expectWeakened(entries: []const scorer.WeakenedTest, line: u32, kind: []const u8) !void {
    const actual = weakenedAt(entries, line);
    try std.testing.expect(actual != null);
    try std.testing.expectEqualStrings(kind, actual.?);
}

fn expectHighRisk(expected: schema.HighRiskPathKind, path: []const u8) !void {
    try std.testing.expect(diff_heuristics.classifyHighRiskPath(path) != null);
    try std.testing.expectEqual(expected, diff_heuristics.classifyHighRiskPath(path).?);
}

fn expectNoHighRisk(path: []const u8) !void {
    const actual = diff_heuristics.classifyHighRiskPath(path);
    try std.testing.expectEqual(@as(?schema.HighRiskPathKind, null), actual);
}

fn expectEscapeKind(entries: []const scorer.EscapeHatch, line: u32, kind: []const u8) !void {
    for (entries) |entry| {
        if (entry.line != line) continue;
        if (std.mem.eql(u8, entry.kind, kind)) return;
    }
    return error.MissingEscapeKind;
}

test "noise classification covers lockfile generated rename and formatting only" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("package-lock.json", "package-lock.json", .modified, 8, 1),
        file("", "dist/bundle.min.js", .added, 2, 0),
        file("src/older.zig", "src/moved.zig", .renamed, 0, 0),
        file("src/format.zig", "src/format.zig", .modified, 1, 1),
        file("src/real.zig", "src/real.zig", .modified, 1, 1),
    };
    const patch =
        \\diff --git a/package-lock.json b/package-lock.json
        \\index 1111111..2222222 100644
        \\--- a/package-lock.json
        \\+++ b/package-lock.json
        \\@@ -1,2 +1,3 @@
        \\ {
        \\+  "lockfileVersion": 3,
        \\ }
        \\diff --git a/dist/bundle.min.js b/dist/bundle.min.js
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/dist/bundle.min.js
        \\@@ -0,0 +1,2 @@
        \\+var a=1;
        \\+var b=2;
        \\diff --git a/src/format.zig b/src/format.zig
        \\index 1111111..2222222 100644
        \\--- a/src/format.zig
        \\+++ b/src/format.zig
        \\@@ -1,2 +1,2 @@
        \\-const x = 1;
        \\+const   x  =   1;
        \\ const y = 2;
        \\diff --git a/src/real.zig b/src/real.zig
        \\index 1111111..2222222 100644
        \\--- a/src/real.zig
        \\+++ b/src/real.zig
        \\@@ -1,2 +1,2 @@
        \\ const x = 1;
        \\-const y = 2;
        \\+const y = 3;
        \\
    ;
    const document: review_git.DiffDocument = .{ .rawPatch = patch, .files = &files };

    var result = try diff_heuristics.analyze(allocator, document);
    defer result.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 5), result.files.len);
    const lockfile = try analysisFor(result.files, "package-lock.json");
    try std.testing.expectEqual(schema.NoiseKind.lockfile, lockfile.noiseKind.?);
    const bundle = try analysisFor(result.files, "dist/bundle.min.js");
    try std.testing.expectEqual(schema.NoiseKind.generated, bundle.noiseKind.?);
    const rename = try analysisFor(result.files, "src/moved.zig");
    try std.testing.expectEqual(schema.NoiseKind.rename_only, rename.noiseKind.?);
    const format = try analysisFor(result.files, "src/format.zig");
    try std.testing.expectEqual(schema.NoiseKind.formatting_only, format.noiseKind.?);
    const real = try analysisFor(result.files, "src/real.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), real.noiseKind);

    for (result.files) |entry| {
        if (entry.noiseKind == null) continue;
        try std.testing.expectEqual(@as(?bool, null), entry.hasMatchingTestChange);
        try std.testing.expectEqual(@as(usize, 0), entry.escapeHatches.len);
    }
    try std.testing.expectEqual(false, real.hasMatchingTestChange.?);
}

test "test pairing covers colocated mirrored and test directory layouts" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/app/foo.zig", "src/app/foo.zig", .modified, 4, 1),
        file("test/app/foo_test.zig", "test/app/foo_test.zig", .modified, 3, 1),
        file("src/ui/button.ts", "src/ui/button.ts", .modified, 2, 1),
        file("src/ui/button.test.ts", "src/ui/button.test.ts", .modified, 2, 1),
        file("src/loader.ts", "src/loader.ts", .modified, 2, 1),
        file("src/__tests__/loader.test.ts", "src/__tests__/loader.test.ts", .modified, 2, 1),
        file("src/parser.rs", "src/parser.rs", .modified, 2, 1),
        file("tests/parser_test.rs", "tests/parser_test.rs", .modified, 2, 1),
        file("src/spec_thing.rb", "src/spec_thing.rb", .modified, 2, 1),
        file("spec/spec_thing_spec.rb", "spec/spec_thing_spec.rb", .modified, 2, 1),
        file("src/lone/bar.zig", "src/lone/bar.zig", .modified, 2, 1),
        file("README.md", "README.md", .modified, 2, 1),
        file("src/legacy.zig", "", .deleted, 0, 9),
        file("src/gone.zig", "src/gone.zig", .modified, 0, 0),
    };
    const document: review_git.DiffDocument = .{ .rawPatch = "", .files = &files };

    var result = try diff_heuristics.analyze(allocator, document);
    defer result.deinit(allocator);

    const foo = try analysisFor(result.files, "src/app/foo.zig");
    try std.testing.expectEqual(true, foo.hasMatchingTestChange.?);
    const button = try analysisFor(result.files, "src/ui/button.ts");
    try std.testing.expectEqual(true, button.hasMatchingTestChange.?);
    const loader = try analysisFor(result.files, "src/loader.ts");
    try std.testing.expectEqual(true, loader.hasMatchingTestChange.?);
    const parser = try analysisFor(result.files, "src/parser.rs");
    try std.testing.expectEqual(true, parser.hasMatchingTestChange.?);
    const spec_thing = try analysisFor(result.files, "src/spec_thing.rb");
    try std.testing.expectEqual(true, spec_thing.hasMatchingTestChange.?);
    const lone = try analysisFor(result.files, "src/lone/bar.zig");
    try std.testing.expectEqual(false, lone.hasMatchingTestChange.?);

    const test_file = try analysisFor(result.files, "test/app/foo_test.zig");
    try std.testing.expectEqual(@as(?bool, null), test_file.hasMatchingTestChange);
    const readme = try analysisFor(result.files, "README.md");
    try std.testing.expectEqual(@as(?bool, null), readme.hasMatchingTestChange);
    const legacy = try analysisFor(result.files, "src/legacy.zig");
    try std.testing.expectEqual(@as(?bool, null), legacy.hasMatchingTestChange);
    const gone = try analysisFor(result.files, "src/gone.zig");
    try std.testing.expectEqual(@as(?bool, null), gone.hasMatchingTestChange);
}

test "deleted test file pairs as removal and surfaces weakened signal" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/target.zig", "src/target.zig", .modified, 1, 0),
        file("test/target_test.zig", "", .deleted, 0, 2),
    };
    const patch =
        \\diff --git a/src/target.zig b/src/target.zig
        \\--- a/src/target.zig
        \\+++ b/src/target.zig
        \\@@ -1,1 +1,2 @@
        \\ const base = 1;
        \\+const next = 2;
        \\diff --git a/test/target_test.zig b/test/target_test.zig
        \\deleted file mode 100644
        \\--- a/test/target_test.zig
        \\+++ /dev/null
        \\@@ -1,2 +0,0 @@
        \\-    try std.testing.expect(true);
        \\-    try std.testing.expect(false);
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const source = try analysisFor(result.files, "src/target.zig");
    try std.testing.expectEqual(false, source.hasMatchingTestChange.?);
    const removed = try analysisFor(result.files, "test/target_test.zig");
    try std.testing.expectEqual(@as(usize, 1), removed.weakenedTests.len);
    try std.testing.expectEqual(@as(u32, 1), removed.weakenedTests[0].line);
    try std.testing.expectEqualStrings(
        diff_heuristics.deleted_test_kind,
        removed.weakenedTests[0].kind,
    );
    try std.testing.expectEqualStrings(
        diff_heuristics.deleted_test_reason,
        removed.weakenedTests[0].reason,
    );

    const signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-heuristics",
        .checkout_root = "/tmp/matcha-heuristics",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &files },
        .config = .{},
    });
    var owned = signals;
    defer owned.deinit(allocator);
    try schema.validateSignals(&owned);
    var test_gap: usize = 0;
    var weakened: usize = 0;
    for (owned.items) |item| {
        if (item.category == .test_gap) test_gap += 1;
        if (item.category == .weakened_test) {
            weakened += 1;
            try std.testing.expectEqualStrings("test/target_test.zig", item.anchor.?.file);
        }
    }
    try std.testing.expectEqual(@as(usize, 1), test_gap);
    try std.testing.expectEqual(@as(usize, 1), weakened);
}

test "mode only change skips test gap and scoring" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/tool.zig", "src/tool.zig", .modified, 0, 0),
    };
    const patch =
        \\diff --git a/src/tool.zig b/src/tool.zig
        \\old mode 100644
        \\new mode 100755
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);
    const entry = try analysisFor(result.files, "src/tool.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), entry.noiseKind);
    try std.testing.expectEqual(@as(?bool, null), entry.hasMatchingTestChange);
    try std.testing.expectEqual(@as(usize, 0), entry.escapeHatches.len);

    const signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-heuristics",
        .checkout_root = "/tmp/matcha-heuristics",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &files },
        .config = .{},
    });
    var owned = signals;
    defer owned.deinit(allocator);
    try schema.validateSignals(&owned);
    try std.testing.expectEqual(@as(u32, 0), owned.files[0].riskScore);
    try std.testing.expectEqual(@as(usize, 0), owned.items.len);
    try std.testing.expectEqual(@as(u32, 0), owned.summary.untestedFiles);
}

test "weakened tests detect skips and deleted assertions on exact lines" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("test/app/foo_test.zig", "test/app/foo_test.zig", .modified, 4, 3),
    };
    const patch =
        \\diff --git a/test/app/foo_test.zig b/test/app/foo_test.zig
        \\index 1111111..2222222 100644
        \\--- a/test/app/foo_test.zig
        \\+++ b/test/app/foo_test.zig
        \\@@ -10,3 +10,4 @@
        \\ test "kept" {
        \\-    try std.testing.expect(true);
        \\+    try std.testing.expect(true);
        \\+    it.skip("later", () => {});
        \\+    return error.SkipZigTest;
        \\@@ -20,3 +21,1 @@
        \\-    try std.testing.expect(ok);
        \\-    try std.testing.expect(more);
        \\ }
        \\
    ;
    const document: review_git.DiffDocument = .{ .rawPatch = patch, .files = &files };

    var result = try diff_heuristics.analyze(allocator, document);
    defer result.deinit(allocator);

    const test_file = try analysisFor(result.files, "test/app/foo_test.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), test_file.noiseKind);
    try std.testing.expectEqual(@as(?bool, null), test_file.hasMatchingTestChange);
    try std.testing.expectEqual(@as(usize, 0), test_file.escapeHatches.len);
    try std.testing.expectEqual(@as(usize, 3), test_file.weakenedTests.len);

    try expectWeakened(test_file.weakenedTests, 12, "skip");
    try expectWeakened(test_file.weakenedTests, 13, "zig-skip");
    try expectWeakened(test_file.weakenedTests, 21, "assertions-removed");
    try std.testing.expectEqualStrings(
        "test skipped",
        test_file.weakenedTests[0].reason,
    );
    try std.testing.expectEqualStrings(
        "assertions deleted without replacement",
        test_file.weakenedTests[2].reason,
    );
}

test "skip only require runner context and ignore comments and strings" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("test/context_test.zig", "test/context_test.zig", .modified, 5, 0),
    };
    const patch =
        \\diff --git a/test/context_test.zig b/test/context_test.zig
        \\--- a/test/context_test.zig
        \\+++ b/test/context_test.zig
        \\@@ -1,1 +1,6 @@
        \\ test "context" {
        \\+    it.skip("a", () => {});
        \\+    // it.only("b") is commented out
        \\+    const label = "describe.skip(";
        \\+    myRunner.skip("c");
        \\+    describe.only("d", () => {});
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const entry = try analysisFor(result.files, "test/context_test.zig");
    try std.testing.expectEqual(@as(usize, 2), entry.weakenedTests.len);
    try expectWeakened(entry.weakenedTests, 2, "skip");
    try expectWeakened(entry.weakenedTests, 6, "only");
    try std.testing.expectEqual(@as(?[]const u8, null), weakenedAt(entry.weakenedTests, 3));
    try std.testing.expectEqual(@as(?[]const u8, null), weakenedAt(entry.weakenedTests, 4));
    try std.testing.expectEqual(@as(?[]const u8, null), weakenedAt(entry.weakenedTests, 5));
}

test "escape hatches use new side lines and ignore context and removed lines" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/core/runner.zig", "src/core/runner.zig", .modified, 5, 1),
    };
    const patch =
        \\diff --git a/src/core/runner.zig b/src/core/runner.zig
        \\index 1111111..2222222 100644
        \\--- a/src/core/runner.zig
        \\+++ b/src/core/runner.zig
        \\@@ -10,2 +10,5 @@
        \\ // TODO context line
        \\-// TODO removed line
        \\+// TODO added line
        \\+value.unwrap()
        \\+// FIXME added line
        \\@@ -50,1 +54,3 @@
        \\ context line
        \\+// eslint-disable-next-line
        \\+catch unreachable
        \\
    ;
    const document: review_git.DiffDocument = .{ .rawPatch = patch, .files = &files };

    var result = try diff_heuristics.analyze(allocator, document);
    defer result.deinit(allocator);

    const entry = try analysisFor(result.files, "src/core/runner.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), entry.noiseKind);
    try std.testing.expectEqual(@as(usize, 5), entry.escapeHatches.len);
    try expectEscape(entry.escapeHatches, 11, "todo");
    try expectEscape(entry.escapeHatches, 12, "unwrap");
    try expectEscape(entry.escapeHatches, 13, "fixme");
    try expectEscape(entry.escapeHatches, 55, "eslint-disable");
    try expectEscape(entry.escapeHatches, 56, "catch-unreachable");
    try expectNoEscape(entry.escapeHatches, 10);
    try std.testing.expectEqual(false, entry.hasMatchingTestChange.?);
}

test "escape hatches skip strings comments and raw strings" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/util/messages.zig", "src/util/messages.zig", .modified, 6, 0),
    };
    const patch =
        \\diff --git a/src/util/messages.zig b/src/util/messages.zig
        \\--- a/src/util/messages.zig
        \\+++ b/src/util/messages.zig
        \\@@ -1,1 +1,7 @@
        \\ const base = 1;
        \\+const one = "catch unreachable";
        \\+const two = "call .unwrap() here";
        \\+const three = "add @ts-ignore to silence";
        \\+const four = "// TODO in a doc string";
        \\+const five = r#"raw .unwrap() text"#;
        \\+// we never want a bare catch {} here
        \\+const six = fetch() catch {};
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const entry = try analysisFor(result.files, "src/util/messages.zig");
    try std.testing.expectEqual(@as(usize, 1), entry.escapeHatches.len);
    try expectEscape(entry.escapeHatches, 8, "empty-catch");
    try expectNoEscape(entry.escapeHatches, 2);
    try expectNoEscape(entry.escapeHatches, 3);
    try expectNoEscape(entry.escapeHatches, 4);
    try expectNoEscape(entry.escapeHatches, 5);
    try expectNoEscape(entry.escapeHatches, 6);
    try expectNoEscape(entry.escapeHatches, 7);
}

test "escape markers stack on one comment line and stay out of strings" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/util/notes.zig", "src/util/notes.zig", .modified, 4, 0),
    };
    const patch =
        \\diff --git a/src/util/notes.zig b/src/util/notes.zig
        \\--- a/src/util/notes.zig
        \\+++ b/src/util/notes.zig
        \\@@ -1,1 +1,5 @@
        \\ const base = 1;
        \\+// TODO and FIXME and HACK and XXX
        \\+value.unwrap()
        \\+// eslint-disable-next-line
        \\+const six = fetch() catch {};
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const entry = try analysisFor(result.files, "src/util/notes.zig");
    try std.testing.expectEqual(@as(usize, 7), entry.escapeHatches.len);
    try expectEscapeKind(entry.escapeHatches, 2, "todo");
    try expectEscapeKind(entry.escapeHatches, 2, "fixme");
    try expectEscapeKind(entry.escapeHatches, 2, "hack");
    try expectEscapeKind(entry.escapeHatches, 2, "xxx");
    try expectEscape(entry.escapeHatches, 3, "unwrap");
    try expectEscape(entry.escapeHatches, 4, "eslint-disable");
    try expectEscape(entry.escapeHatches, 5, "empty-catch");
}

test "high risk path classification covers all five categories" {
    try expectHighRisk(.migration, "db/migrations/001_init.sql");
    try expectHighRisk(.migration, "migrations/2024_add_orders.sql");
    try expectNoHighRisk("src/main.zig");
    try expectNoHighRisk("README.md");
}

test "auth token boundaries match snake case and digit suffixes" {
    const cases = [_]struct { path: []const u8, expected: ?schema.HighRiskPathKind }{
        .{ .path = "src/oauth2/token.ts", .expected = .auth },
        .{ .path = "src/jwt_util.zig", .expected = .auth },
        .{ .path = "src/permission_check.zig", .expected = .auth },
        .{ .path = "src/session_store.zig", .expected = .auth },
        .{ .path = "src/auth_handler.zig", .expected = .auth },
        .{ .path = "src/AuthService.ts", .expected = .auth },
        .{ .path = "src/auth/session_store.zig", .expected = .auth },
        .{ .path = "src/oauth/callback.rb", .expected = .auth },
        .{ .path = "src/rbac/rules.zig", .expected = .auth },
        .{ .path = "src/authentication.zig", .expected = .auth },
        .{ .path = "src/author.zig", .expected = null },
        .{ .path = "src/authors.zig", .expected = null },
        .{ .path = "src/vendorized.zig", .expected = null },
        .{ .path = ".github/workflows/ci.yml", .expected = .ci },
        .{ .path = "Dockerfile", .expected = .ci },
        .{ .path = "terraform/main.tf", .expected = .ci },
        .{ .path = "k8s/deployment.yaml", .expected = .ci },
        .{ .path = "schemas/plan.schema.json", .expected = .schema },
        .{ .path = "src/db/orders.sql", .expected = .schema },
        .{ .path = "proto/orders.proto", .expected = .schema },
        .{ .path = ".env.local", .expected = .config },
        .{ .path = "package.json", .expected = .config },
        .{ .path = "build.zig", .expected = .config },
        .{ .path = "Cargo.toml", .expected = .config },
        .{ .path = "pom.xml", .expected = .config },
    };
    for (cases) |entry| {
        const actual = diff_heuristics.classifyHighRiskPath(entry.path);
        try std.testing.expectEqual(entry.expected, actual);
    }
}

test "generated marker probe is scoped to leading comment lines" {
    const allocator = std.testing.allocator;
    const self_path = "src/review/signals/diff_heuristics.zig";
    var files = [_]review_git.DiffFileSummary{
        file("src/mentions.zig", "src/mentions.zig", .modified, 1, 0),
        file("src/header_code.zig", "src/header_code.zig", .modified, 1, 0),
        file("src/header_comment.zig", "src/header_comment.zig", .modified, 1, 0),
        file(self_path, self_path, .modified, 1, 0),
    };
    const leading_patch =
        \\diff --git a/src/mentions.zig b/src/mentions.zig
        \\--- a/src/mentions.zig
        \\+++ b/src/mentions.zig
        \\@@ -500,1 +500,2 @@
        \\ const base = 1;
        \\+const prose = "this file is @generated by nobody";
        \\diff --git a/src/header_code.zig b/src/header_code.zig
        \\--- a/src/header_code.zig
        \\+++ b/src/header_code.zig
        \\@@ -2,1 +2,2 @@
        \\ const base = 1;
        \\+const tag = "@generated";
        \\diff --git a/src/header_comment.zig b/src/header_comment.zig
        \\--- a/src/header_comment.zig
        \\+++ b/src/header_comment.zig
        \\@@ -1,1 +1,2 @@
        \\ const base = 1;
        \\+// @generated by tool
        \\
    ;
    const own_patch = try std.fmt.allocPrint(
        allocator,
        "diff --git a/{s} b/{s}\n--- a/{s}\n+++ b/{s}\n@@ -446,1 +446,2 @@\n" ++
            "    if (std.mem.indexOf(u8, body, \"@generated\") != null) return true;\n" ++
            "+    if (std.mem.indexOf(u8, body, \"DO NOT EDIT\") != null) return true;\n",
        .{ self_path, self_path, self_path, self_path },
    );
    defer allocator.free(own_patch);
    const patch = try std.mem.concat(allocator, u8, &.{ leading_patch, own_patch });
    defer allocator.free(patch);

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const mentions = try analysisFor(result.files, "src/mentions.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), mentions.noiseKind);
    const header_code = try analysisFor(result.files, "src/header_code.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), header_code.noiseKind);
    const header_comment = try analysisFor(result.files, "src/header_comment.zig");
    try std.testing.expectEqual(schema.NoiseKind.generated, header_comment.noiseKind.?);
    const own_source = try analysisFor(result.files, self_path);
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), own_source.noiseKind);
}

test "noise file before a source file does not stall escape hatches" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("dist/bundle.js", "dist/bundle.js", .modified, 1, 0),
        file("src/app.zig", "src/app.zig", .modified, 1, 0),
    };
    const patch =
        \\diff --git a/dist/bundle.js b/dist/bundle.js
        \\--- a/dist/bundle.js
        \\+++ b/dist/bundle.js
        \\@@ -1,1 +1,2 @@
        \\ var a = 1;
        \\+try{a()}catch{}
        \\diff --git a/src/app.zig b/src/app.zig
        \\--- a/src/app.zig
        \\+++ b/src/app.zig
        \\@@ -1,1 +1,2 @@
        \\ const base = 1;
        \\+// TODO real hatch
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const noise = try analysisFor(result.files, "dist/bundle.js");
    try std.testing.expectEqual(schema.NoiseKind.generated, noise.noiseKind.?);
    try std.testing.expectEqual(@as(usize, 0), noise.escapeHatches.len);
    const app = try analysisFor(result.files, "src/app.zig");
    try std.testing.expectEqual(@as(usize, 1), app.escapeHatches.len);
    try expectEscape(app.escapeHatches, 2, "todo");
}

test "noise test file before a test file does not stall weakened tests" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("vendor/a.test.js", "vendor/a.test.js", .modified, 1, 0),
        file("test/b_test.zig", "test/b_test.zig", .modified, 1, 0),
    };
    const patch =
        \\diff --git a/vendor/a.test.js b/vendor/a.test.js
        \\--- a/vendor/a.test.js
        \\+++ b/vendor/a.test.js
        \\@@ -1,1 +1,2 @@
        \\ describe("a", () => {
        \\+    it.skip("later", () => {});
        \\diff --git a/test/b_test.zig b/test/b_test.zig
        \\--- a/test/b_test.zig
        \\+++ b/test/b_test.zig
        \\@@ -1,1 +1,2 @@
        \\ test "b" {
        \\+    it.only("now", () => {});
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const noise = try analysisFor(result.files, "vendor/a.test.js");
    try std.testing.expectEqual(schema.NoiseKind.generated, noise.noiseKind.?);
    try std.testing.expectEqual(@as(usize, 0), noise.weakenedTests.len);
    const test_file = try analysisFor(result.files, "test/b_test.zig");
    try std.testing.expectEqual(@as(usize, 1), test_file.weakenedTests.len);
    try expectWeakened(test_file.weakenedTests, 2, "only");
}

test "quoted non ascii paths decode to the raw document path" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/café.zig", "src/café.zig", .modified, 1, 0),
    };
    const patch =
        \\diff --git "a/src/caf\303\251.zig" "b/src/caf\303\251.zig"
        \\--- "a/src/caf\303\251.zig"
        \\+++ "b/src/caf\303\251.zig"
        \\@@ -1,1 +1,2 @@
        \\ const base = 1;
        \\+// TODO unicode path
        \\
    ;

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);

    const entry = try analysisFor(result.files, "src/café.zig");
    try std.testing.expectEqual(@as(usize, 1), entry.escapeHatches.len);
    try expectEscape(entry.escapeHatches, 2, "todo");
    try std.testing.expectEqual(false, entry.hasMatchingTestChange.?);
}

test "empty deleted added and malformed patches classify without failing" {
    const allocator = std.testing.allocator;

    var empty_result = try diff_heuristics.analyze(allocator, .{ .rawPatch = "", .files = &.{} });
    defer empty_result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 0), empty_result.files.len);

    var deleted_files = [_]review_git.DiffFileSummary{
        file("src/old.zig", "", .deleted, 0, 3),
    };
    const deleted_patch =
        \\diff --git a/src/old.zig b/src/old.zig
        \\deleted file mode 100644
        \\--- a/src/old.zig
        \\+++ /dev/null
        \\@@ -1,3 +0,0 @@
        \\-const a = 1;
        \\-const b = 2;
        \\-const c = 3;
        \\
    ;
    const deleted_document: review_git.DiffDocument = .{
        .rawPatch = deleted_patch,
        .files = &deleted_files,
    };
    var deleted_result = try diff_heuristics.analyze(allocator, deleted_document);
    defer deleted_result.deinit(allocator);
    const deleted = try analysisFor(deleted_result.files, "src/old.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), deleted.noiseKind);
    try std.testing.expectEqual(@as(?bool, null), deleted.hasMatchingTestChange);
    try std.testing.expectEqual(@as(usize, 0), deleted.escapeHatches.len);

    var added_files = [_]review_git.DiffFileSummary{
        file("", "src/new/module.zig", .added, 2, 0),
    };
    const added_patch =
        \\diff --git a/src/new/module.zig b/src/new/module.zig
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/src/new/module.zig
        \\@@ -0,0 +1,2 @@
        \\+// TODO first
        \\+const value = thing.unwrap();
        \\
    ;
    const added_document: review_git.DiffDocument = .{
        .rawPatch = added_patch,
        .files = &added_files,
    };
    var added_result = try diff_heuristics.analyze(allocator, added_document);
    defer added_result.deinit(allocator);
    const added = try analysisFor(added_result.files, "src/new/module.zig");
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), added.noiseKind);
    try std.testing.expectEqual(false, added.hasMatchingTestChange.?);
    try std.testing.expectEqual(@as(usize, 2), added.escapeHatches.len);
    try expectEscape(added.escapeHatches, 1, "todo");
    try expectEscape(added.escapeHatches, 2, "unwrap");

    var broken_files = [_]review_git.DiffFileSummary{
        file("src/broken.zig", "src/broken.zig", .modified, 1, 0),
    };
    const broken_patch =
        \\diff --git a/src/broken.zig b/src/broken.zig
        \\index 1111111..2222222 100644
        \\--- a/src/broken.zig
        \\+++ b/src/broken.zig
        \\@@ -x,y +1 @@
        \\+// TODO not attributed
        \\@@ -1
        \\+// TODO still not attributed
        \\@@ -3,1 +7,3 @@
        \\ context line
        \\+// TODO real line
        \\
    ;
    const broken_document: review_git.DiffDocument = .{
        .rawPatch = broken_patch,
        .files = &broken_files,
    };
    var broken_result = try diff_heuristics.analyze(allocator, broken_document);
    defer broken_result.deinit(allocator);
    const broken = try analysisFor(broken_result.files, "src/broken.zig");
    try std.testing.expectEqual(@as(usize, 1), broken.escapeHatches.len);
    try std.testing.expectEqual(@as(u32, 8), broken.escapeHatches[0].line);
    try std.testing.expectEqualStrings("todo", broken.escapeHatches[0].kind);
}

test "per file cap keeps trailing files and marks truncation" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("src/big.zig", "src/big.zig", .modified, 300, 0),
        file("src/small.zig", "src/small.zig", .modified, 1, 0),
    };
    var patch: std.ArrayList(u8) = .empty;
    defer patch.deinit(allocator);
    try patch.appendSlice(allocator, "diff --git a/src/big.zig b/src/big.zig\n");
    try patch.appendSlice(allocator, "--- a/src/big.zig\n+++ b/src/big.zig\n");
    try patch.appendSlice(allocator, "@@ -1,0 +1,300 @@\n");
    var line: u32 = 1;
    while (line <= 300) : (line += 1) {
        const text = try std.fmt.allocPrint(allocator, "+// TODO {d}\n", .{line});
        defer allocator.free(text);
        try patch.appendSlice(allocator, text);
    }
    try patch.appendSlice(allocator, "diff --git a/src/small.zig b/src/small.zig\n");
    try patch.appendSlice(allocator, "--- a/src/small.zig\n+++ b/src/small.zig\n");
    try patch.appendSlice(allocator, "@@ -1,0 +1,1 @@\n+// TODO once\n");

    const document: review_git.DiffDocument = .{ .rawPatch = patch.items, .files = &files };
    var result = try diff_heuristics.analyze(allocator, document);
    defer result.deinit(allocator);

    const big = try analysisFor(result.files, "src/big.zig");
    try std.testing.expectEqual(diff_heuristics.max_entries_per_file + 1, big.escapeHatches.len);
    const truncated = big.escapeHatches[diff_heuristics.max_entries_per_file];
    try std.testing.expectEqualStrings(diff_heuristics.truncated_kind, truncated.kind);
    const small = try analysisFor(result.files, "src/small.zig");
    try std.testing.expectEqual(@as(usize, 1), small.escapeHatches.len);
    try expectEscape(small.escapeHatches, 1, "todo");
}

test "analyze degrades gracefully past ten thousand diff files" {
    const allocator = std.testing.allocator;
    const count: usize = 10_050;
    const files = try allocator.alloc(review_git.DiffFileSummary, count);
    defer allocator.free(files);
    var allocated: usize = 0;
    defer {
        for (files[0..allocated]) |entry| allocator.free(entry.newPath);
    }
    for (files, 0..) |*slot, index| {
        const path = try std.fmt.allocPrint(allocator, "src/gen_{d}.zig", .{index});
        slot.* = file("", path, .modified, 0, 0);
        allocated += 1;
    }

    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = "", .files = files });
    defer result.deinit(allocator);
    try std.testing.expectEqual(count, result.files.len);
}

test "pipeline degrades past the record cap without panicking" {
    const allocator = std.testing.allocator;
    const count: usize = review_schema.max_records + 1;
    const files = try allocator.alloc(review_git.DiffFileSummary, count);
    defer allocator.free(files);
    @memset(files, file("", "src/capped.zig", .modified, 1, 0));

    const outcome = pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-diff-heuristics",
        .checkout_root = "/tmp/matcha-diff-heuristics",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = "", .files = files },
        .config = .{},
    });
    try std.testing.expectError(error.InvalidDocument, outcome);
}

test "pipeline applies diff heuristics before other stages" {
    const allocator = std.testing.allocator;
    var files = [_]review_git.DiffFileSummary{
        file("package-lock.json", "package-lock.json", .modified, 4, 1),
        file("src/core/runner.zig", "src/core/runner.zig", .modified, 3, 0),
        file("db/migrations/001_init.sql", "db/migrations/001_init.sql", .added, 2, 0),
    };
    const patch =
        \\diff --git a/package-lock.json b/package-lock.json
        \\--- a/package-lock.json
        \\+++ b/package-lock.json
        \\@@ -1,1 +1,4 @@
        \\ {
        \\+  "lockfileVersion": 3,
        \\diff --git a/src/core/runner.zig b/src/core/runner.zig
        \\--- a/src/core/runner.zig
        \\+++ b/src/core/runner.zig
        \\@@ -1,1 +1,4 @@
        \\ const base = 1;
        \\+// TODO tighten
        \\+const second = 2;
        \\+const third = 3;
        \\diff --git a/db/migrations/001_init.sql b/db/migrations/001_init.sql
        \\new file mode 100644
        \\--- /dev/null
        \\+++ b/db/migrations/001_init.sql
        \\@@ -0,0 +1,2 @@
        \\+CREATE TABLE orders (id integer);
        \\+CREATE INDEX orders_id ON orders (id);
        \\
    ;

    const signals = try pipeline.analyze(allocator, std.testing.io, .{
        .repo_root = "/tmp/matcha-diff-heuristics",
        .checkout_root = "/tmp/matcha-diff-heuristics",
        .base_sha = "1111111111111111111111111111111111111111",
        .head_sha = "2222222222222222222222222222222222222222",
        .diff = .{ .rawPatch = patch, .files = &files },
        .config = .{},
    });
    var owned = signals;
    defer owned.deinit(allocator);
    try schema.validateSignals(&owned);
    try schema.validateUniqueIds(allocator, owned.items);

    try std.testing.expectEqual(@as(usize, 3), owned.files.len);
    const lockfile = owned.files[0];
    try std.testing.expectEqual(schema.NoiseKind.lockfile, lockfile.noiseKind.?);
    try std.testing.expectEqual(schema.RiskTier.noise, lockfile.riskTier);

    const runner = owned.files[1];
    try std.testing.expectEqual(@as(?schema.NoiseKind, null), runner.noiseKind);
    try std.testing.expectEqual(false, runner.hasMatchingTestChange.?);
    try std.testing.expectEqual(@as(u32, 1), runner.escapeHatchCount);

    const migration = owned.files[2];
    const category = migration.highRiskPathCategory;
    try std.testing.expectEqual(schema.HighRiskPathKind.migration, category.?);

    try std.testing.expectEqual(@as(u32, 1), owned.summary.noiseFiles);
    try std.testing.expectEqual(@as(u32, 1), owned.summary.untestedFiles);
    try std.testing.expectEqual(@as(u32, 1), owned.summary.escapeHatches);
    try std.testing.expectEqual(@as(u32, 1), owned.summary.highRiskPaths);

    var escape_items: usize = 0;
    var test_gap_items: usize = 0;
    var high_risk_items: usize = 0;
    for (owned.items) |item| {
        switch (item.category) {
            .escape_hatch => {
                escape_items += 1;
                try std.testing.expect(item.anchor != null);
                try std.testing.expectEqual(review_schema.AnchorSide.new, item.anchor.?.side);
                try std.testing.expectEqual(@as(u32, 2), item.anchor.?.startLine);
                try std.testing.expectEqual(item.anchor.?.startLine, item.anchor.?.endLine);
            },
            .test_gap => test_gap_items += 1,
            .high_risk_path => high_risk_items += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), escape_items);
    try std.testing.expectEqual(@as(usize, 1), test_gap_items);
    try std.testing.expectEqual(@as(usize, 1), high_risk_items);
}

fn allocationProbe(allocator: std.mem.Allocator) !void {
    var files = [_]review_git.DiffFileSummary{
        file("package-lock.json", "package-lock.json", .modified, 4, 1),
        file("src/core/runner.zig", "src/core/runner.zig", .modified, 4, 1),
        file("test/core/runner_test.zig", "test/core/runner_test.zig", .modified, 2, 1),
        file("test/gone_test.zig", "", .deleted, 0, 2),
        file("src/café.zig", "src/café.zig", .modified, 2, 0),
        file("src/tool.zig", "src/tool.zig", .modified, 0, 0),
    };
    const patch =
        \\diff --git a/package-lock.json b/package-lock.json
        \\--- a/package-lock.json
        \\+++ b/package-lock.json
        \\@@ -1,1 +1,4 @@
        \\ {
        \\+  "lockfileVersion": 3,
        \\diff --git a/src/core/runner.zig b/src/core/runner.zig
        \\--- a/src/core/runner.zig
        \\+++ b/src/core/runner.zig
        \\@@ -1,1 +1,4 @@
        \\ const base = 1;
        \\+// TODO tighten
        \\+value.unwrap()
        \\+const other = run() catch {};
        \\diff --git a/test/core/runner_test.zig b/test/core/runner_test.zig
        \\--- a/test/core/runner_test.zig
        \\+++ b/test/core/runner_test.zig
        \\@@ -4,3 +4,3 @@
        \\ test "runner" {
        \\-    try std.testing.expect(true);
        \\+    return error.SkipZigTest;
        \\
        \\diff --git a/test/gone_test.zig b/test/gone_test.zig
        \\deleted file mode 100644
        \\--- a/test/gone_test.zig
        \\+++ /dev/null
        \\@@ -1,2 +0,0 @@
        \\-    try std.testing.expect(true);
        \\-    try std.testing.expect(false);
        \\diff --git "a/src/caf\303\251.zig" "b/src/caf\303\251.zig"
        \\--- "a/src/caf\303\251.zig"
        \\+++ "b/src/caf\303\251.zig"
        \\@@ -1,1 +1,3 @@
        \\ const base = 1;
        \\+// TODO unicode path
        \\+const next = 2;
        \\diff --git a/src/tool.zig b/src/tool.zig
        \\--- a/src/tool.zig
        \\+++ b/src/tool.zig
        \\old mode 100644
        \\new mode 100755
        \\
    ;
    var result = try diff_heuristics.analyze(allocator, .{ .rawPatch = patch, .files = &files });
    defer result.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 6), result.files.len);
    try std.testing.expectEqual(@as(usize, 3), result.files[1].escapeHatches.len);
    try std.testing.expectEqual(@as(usize, 2), result.files[2].weakenedTests.len);
    try std.testing.expectEqual(@as(usize, 1), result.files[3].weakenedTests.len);
    try std.testing.expectEqual(@as(usize, 1), result.files[4].escapeHatches.len);
    try std.testing.expectEqual(schema.NoiseKind.lockfile, result.files[0].noiseKind.?);
}

test "hunkRangesAlloc keeps hunks and file attribution across lookalike content lines" {
    const allocator = std.testing.allocator;
    var diff_files = [_]review_git.DiffFileSummary{
        file("src/A.java", "src/A.java", .modified, 2, 2),
        file("src/B.java", "src/B.java", .modified, 2, 0),
    };
    const patch = "diff --git a/src/A.java b/src/A.java\n" ++
        "--- a/src/A.java\n" ++
        "+++ b/src/A.java\n" ++
        "@@ -4,3 +4,3 @@\n" ++
        "--- stale separator note\n" ++
        "+++ src/B.java\n" ++
        " keep\n" ++
        "@@ -40,3 +40,3 @@\n" ++
        "--- another note\n" ++
        "+// other note\n" ++
        " keep\n" ++
        "diff --git a/src/B.java b/src/B.java\n" ++
        "--- a/src/B.java\n" ++
        "+++ b/src/B.java\n" ++
        "@@ -7,2 +7,3 @@\n" ++
        "--- src/A.java\n" ++
        "+// added\n" ++
        " keep\n";

    const ranges = try diff_heuristics.hunkRangesAlloc(allocator, .{
        .rawPatch = patch,
        .files = &diff_files,
    });
    defer if (ranges.len > 0) allocator.free(ranges);

    try std.testing.expectEqual(@as(usize, 3), ranges.len);
    try std.testing.expectEqualStrings("src/A.java", ranges[0].path);
    try std.testing.expectEqual(@as(u32, 4), ranges[0].oldStart);
    try std.testing.expectEqual(@as(u32, 4), ranges[0].newStart);
    try std.testing.expectEqualStrings("src/A.java", ranges[1].path);
    try std.testing.expectEqual(@as(u32, 40), ranges[1].oldStart);
    try std.testing.expectEqual(@as(u32, 40), ranges[1].newStart);
    try std.testing.expectEqualStrings("src/B.java", ranges[2].path);
    try std.testing.expectEqual(@as(u32, 7), ranges[2].oldStart);
    try std.testing.expectEqual(@as(u32, 3), ranges[2].newCount);
}

test "diff heuristics release every allocation at each failure index" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, allocationProbe, .{});
}
