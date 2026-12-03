const std = @import("std");
const subject = @import("../../src/review/review.zig");
const cli = @import("../../src/cli.zig");
const schema = @import("../../src/review/review_schema.zig");
const signals_schema = @import("../../src/review/signals/schema.zig");

test "review help documents local ranges and PR links" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try subject.writeHelp(&output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "<start-commit|pr-url>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--scip") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--base-scip") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--no-index") == null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--read-only") == null);
}

test "review exit status treats empty and mixed persona runs as ok and all-failed as failure" {
    try std.testing.expectEqual(subject.ExitCode.ok, subject.exitCodeForReviews(&.{}));
    const failed = [_]schema.PersonaReview{.{ .personaId = "security", .personaName = "Security", .description = "Review", .backend = "codex", .model = "model", .status = .failed, .errorMessage = "failed", .durationMs = 1, .summary = "", .findings = &.{} }};
    try std.testing.expectEqual(subject.ExitCode.failure, subject.exitCodeForReviews(&failed));
    var skipped_copy = failed;
    skipped_copy[0].status = .skipped;
    try std.testing.expectEqual(subject.ExitCode.failure, subject.exitCodeForReviews(&skipped_copy));
    var partial = failed;
    partial[0].status = .ok;
    try std.testing.expectEqual(subject.ExitCode.ok, subject.exitCodeForReviews(&partial));
    const mixed = [_]schema.PersonaReview{ failed[0], .{ .personaId = "correctness", .personaName = "Correctness", .description = "Review", .backend = "codex", .model = "model", .status = .ok, .durationMs = 1, .summary = "", .findings = &.{} } };
    try std.testing.expectEqual(subject.ExitCode.ok, subject.exitCodeForReviews(&mixed));
}

const backend = @import("../../src/loop/loop_backend.zig");
const worktree = @import("../../src/review/review_worktree.zig");

fn writeExecutable(dir: std.Io.Dir, name: []const u8, text: []const u8) !void {
    const file = try dir.createFile(std.testing.io, name, .{ .permissions = .executable_file });
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, text);
}

const MockReviewer = struct {
    checkout: []const u8,
    calls: usize = 0,

    fn turn(context: *anyopaque, request: backend.TurnRequest) !backend.TurnExecutionResult {
        const self: *MockReviewer = @ptrCast(@alignCast(context));
        try std.testing.expectEqual(.path, std.meta.activeTag(request.cwd));
        try std.testing.expectEqualStrings(self.checkout, request.cwd.path);
        self.calls += 1;
        const response = try request.allocator.dupe(u8, "{\"summary\":\"Reviewed the fixture\",\"findings\":[]}");
        errdefer request.allocator.free(response);
        return .{
            .allocator = request.allocator,
            .exit_code = 0,
            .session_id = null,
            .tokens_used = 0,
            .last_assistant_text = response,
            .stderr_tail = &.{},
            .was_interrupted = false,
        };
    }
};

test "PR review resolves metadata and uses a cached detached checkout to write an artifact" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const head = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
    const url = "https://github.com/example/orders/pull/17";
    try writeExecutable(tmp.dir, "fixture-gh",
        \\#!/bin/sh
        \\set -eu
        \\test "$1 $2 $3" = 'pr view https://github.com/example/orders/pull/17'
        \\printf '%s\n' '{"number":17,"title":"Check orders","url":"https://github.com/example/orders/pull/17","baseRefName":"main","baseRefOid":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","headRefName":"review","headRefOid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","commits":[{"oid":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb","messageHeadline":"Check orders"}]}'
    );
    try writeExecutable(tmp.dir, "fixture-git",
        \\#!/bin/sh
        \\set -eu
        \\if [ "$1" = "-c" ]; then shift 2; fi
        \\case "$1 $2" in
        \\  'remote get-url') printf '%s\n' 'git@github.com:example/orders.git';;
        \\  'rev-parse --show-toplevel') pwd -P;;
        \\  'rev-parse --verify')
        \\    case "$3" in
        \\      --end-of-options) printf '%s\n' aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa;;
        \\      *) printf '%s\n' bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb;;
        \\    esac;;
        \\  'check-ref-format refs/heads/main'|'cat-file -e') ;;
        \\  'worktree add') test "$3 $4" = '--detach --'; mkdir "$5";;
        \\  'log --format=%H%x1f%s') printf 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\037Check orders\n';;
        \\  'diff --name-status') printf 'M\000Order.java\000';;
        \\  'diff --numstat') printf '1\t1\tOrder.java\000';;
        \\  'diff --no-color') printf '%s\n' 'diff --git a/Order.java b/Order.java' '--- a/Order.java' '+++ b/Order.java' '@@ -1 +1 @@' '-class Order {}' '+class Order { int total; }';;
        \\  *) exit 1;;
        \\esac
    );
    const git = try std.fs.path.join(allocator, &.{ root, "fixture-git" });
    defer allocator.free(git);
    const gh = try std.fs.path.join(allocator, &.{ root, "fixture-gh" });
    defer allocator.free(gh);
    try tmp.dir.symLink(io, root, "output-link", .{});
    const output = try std.fs.path.join(allocator, &.{ root, "output-link", "review.html" });
    defer allocator.free(output);
    const checkout = try worktree.cachePathAlloc(allocator, root, root, 17, head);
    defer allocator.free(checkout);

    var mock: MockReviewer = .{ .checkout = checkout };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();
    for (0..2) |_| {
        const code = try subject.runWithServices(allocator, io, &.{ url, "--backend", "codex", "--only", "correctness", "--quiet", "-o", output }, &stdout.writer, &stderr.writer, &environment, .{ .context = &mock, .runTurnFn = MockReviewer.turn }, .{
            .git_program = git,
            .gh_program = gh,
            .cwd = root,
            .cache_root = root,
            .user_config_path = absent_user_config_path,
        });
        try std.testing.expectEqual(subject.ExitCode.ok, code);
    }
    try std.testing.expectEqual(@as(usize, 2), mock.calls);
    const html = try tmp.dir.readFileAlloc(io, "review.html", allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);
    const marker = "id=\"review-data\">";
    const start = std.mem.indexOf(u8, html, marker).? + marker.len;
    const end = std.mem.indexOfPos(u8, html, start, "</script>").?;
    var document = try schema.parseAndValidate(allocator, html[start..end]);
    defer document.deinit(allocator);
    try std.testing.expectEqual(.pr, document.source.kind);
    try std.testing.expectEqualStrings(checkout, document.source.checkoutRoot);
    try std.testing.expectEqual(@as(?u32, 17), document.source.prNumber);
    try std.testing.expectEqualStrings(head, document.source.headSha);
    try std.testing.expectEqualStrings("Order.java", document.diff.files[0].newPath);
}

const absent_user_config_path = ".zig-cache/absent-review-user-config.json";

fn runGit(allocator: std.mem.Allocator, io: std.Io, cwd: []const u8, argv: []const []const u8) ![]u8 {
    const res = try std.process.run(allocator, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .stdout_limit = .limited(1024 * 1024),
        .stderr_limit = .limited(1024 * 1024),
    });
    defer allocator.free(res.stderr);
    errdefer allocator.free(res.stdout);
    try std.testing.expect(res.term.success());
    return res.stdout;
}

fn initGitRepo(allocator: std.mem.Allocator, io: std.Io, repo_root: []const u8) !void {
    const commands = [_][]const []const u8{
        &.{ "git", "init", "-q" },
        &.{ "git", "config", "user.email", "test@example.com" },
        &.{ "git", "config", "user.name", "Test User" },
    };
    for (commands) |argv| {
        const out = try runGit(allocator, io, repo_root, argv);
        allocator.free(out);
    }
}

fn commitAll(allocator: std.mem.Allocator, io: std.Io, repo_root: []const u8, msg: []const u8) ![]u8 {
    const add_out = try runGit(allocator, io, repo_root, &.{ "git", "add", "-A" });
    allocator.free(add_out);
    const commit_out = try runGit(allocator, io, repo_root, &.{ "git", "commit", "-q", "-m", msg });
    allocator.free(commit_out);
    const sha_raw = try runGit(allocator, io, repo_root, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(sha_raw);
    const trimmed = std.mem.trimEnd(u8, sha_raw, "\r\n");
    return allocator.dupe(u8, trimmed);
}

test "review clean removes cached review worktrees" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    try tmp.dir.createDirPath(io, "repo/src");
    try initGitRepo(allocator, io, repo_dir);

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App {}\n" });
    const base_sha = try commitAll(allocator, io, repo_dir, "base");
    defer allocator.free(base_sha);

    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);

    {
        const checkout = try worktree.acquireForSha(allocator, io, "git", cache_root, repo_dir, base_sha);
        checkout.deinit(allocator, io);
    }

    const base_wt_path = try worktree.cachePathForShaAlloc(allocator, cache_root, repo_dir, base_sha);
    defer allocator.free(base_wt_path);
    try std.Io.Dir.accessAbsolute(io, base_wt_path, .{});

    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();
    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ "clean", "--repo", repo_dir },
        &stdout.writer,
        &stderr.writer,
        &environment,
        null,
        .{
            .cwd = repo_dir,
            .cache_root = cache_root,
        },
    );
    try std.testing.expectEqual(subject.ExitCode.ok, code);
    try std.testing.expectEqualStrings("Removed 1 cached review worktrees.\n", stdout.written());
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(io, base_wt_path, .{}));
}

const CountingReviewer = struct {
    checkout: []const u8,
    calls: std.atomic.Value(usize) = .init(0),

    fn turn(context: *anyopaque, request: backend.TurnRequest) !backend.TurnExecutionResult {
        const self: *CountingReviewer = @ptrCast(@alignCast(context));
        try std.testing.expectEqual(.path, std.meta.activeTag(request.cwd));
        try std.testing.expectEqualStrings(self.checkout, request.cwd.path);
        _ = self.calls.fetchAdd(1, .monotonic);
        const response = try request.allocator.dupe(
            u8,
            "{\"summary\":\"Reviewed the fixture\",\"findings\":[]}",
        );
        errdefer request.allocator.free(response);
        return .{
            .allocator = request.allocator,
            .exit_code = 0,
            .session_id = null,
            .tokens_used = 0,
            .last_assistant_text = response,
            .stderr_tail = &.{},
            .was_interrupted = false,
        };
    }
};

const BriefCaptureReviewer = struct {
    checkout: []const u8,
    calls: std.atomic.Value(usize) = .init(0),
    prompt: ?[]u8 = null,

    fn deinit(self: *BriefCaptureReviewer) void {
        if (self.prompt) |text| std.testing.allocator.free(text);
        self.prompt = null;
    }

    fn turn(context: *anyopaque, request: backend.TurnRequest) !backend.TurnExecutionResult {
        const self: *BriefCaptureReviewer = @ptrCast(@alignCast(context));
        try std.testing.expectEqual(.path, std.meta.activeTag(request.cwd));
        try std.testing.expectEqualStrings(self.checkout, request.cwd.path);
        if (self.calls.fetchAdd(1, .monotonic) == 0) {
            self.prompt = try std.testing.allocator.dupe(u8, request.prompt);
        }
        const response = try request.allocator.dupe(u8, "{\"summary\":\"Reviewed the fixture\",\"findings\":[]}");
        errdefer request.allocator.free(response);
        return .{
            .allocator = request.allocator,
            .exit_code = 0,
            .session_id = null,
            .tokens_used = 0,
            .last_assistant_text = response,
            .stderr_tail = &.{},
            .was_interrupted = false,
        };
    }
};

fn expectDeterministicSignals(document: *const schema.ReviewDocument) !void {
    try std.testing.expectEqual(@as(u32, 2), document.schemaVersion);
    const signals = document.signals orelse return error.MissingSignals;
    try std.testing.expectEqual(@as(u32, 0), signals.summary.highRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.mediumRiskFiles);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.lowRiskFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.noiseFiles);
    try std.testing.expect(signals.summary.historyAvailable);
    try std.testing.expectEqual(@as(u32, 365), signals.summary.historyDays);
    try std.testing.expectEqual(@as(u32, 2000), signals.summary.historyCommitCap);
    try std.testing.expectEqual(@as(usize, 0), signals.summary.missingCoChanges.len);
    try std.testing.expectEqual(@as(u32, 1), signals.summary.untestedFiles);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.highRiskPaths);
    try std.testing.expectEqual(@as(u32, 0), signals.summary.escapeHatches);
    try std.testing.expectEqual(@as(usize, 1), signals.files.len);
    try std.testing.expectEqualStrings("src/App.java", signals.files[0].path);
    try std.testing.expectEqual(@as(u32, 8), signals.files[0].riskScore);
    try std.testing.expectEqual(@as(usize, 1), signals.files[0].riskReasons.len);
    try std.testing.expectEqualStrings("No test change", signals.files[0].riskReasons[0]);
    try std.testing.expectEqual(false, signals.files[0].hasMatchingTestChange.?);
    try std.testing.expectEqual(@as(u32, 0), signals.files[0].escapeHatchCount);
    try std.testing.expectEqual(@as(usize, 0), signals.files[0].functions.len);
    try std.testing.expectEqual(@as(usize, 1), signals.items.len);
    try std.testing.expectEqual(signals_schema.SignalCategory.test_gap, signals.items[0].category);
}

fn readReviewDocument(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator, name: []const u8) !schema.ReviewDocument {
    const html = try tmp.dir.readFileAlloc(std.testing.io, name, allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);
    const marker = "id=\"review-data\">";
    const start = std.mem.indexOf(u8, html, marker).? + marker.len;
    const end = std.mem.indexOfPos(u8, html, start, "</script>").?;
    return schema.parseAndValidate(allocator, html[start..end]);
}

fn seedTwoCommitRepo(tmp: *std.testing.TmpDir, allocator: std.mem.Allocator, io: std.Io, repo_dir: []const u8) ![]u8 {
    try tmp.dir.createDirPath(io, "repo/src");
    try initGitRepo(allocator, io, repo_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App {}\n" });
    const base_sha = try commitAll(allocator, io, repo_dir, "base");
    errdefer allocator.free(base_sha);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int total; }\n" });
    const head_sha = try commitAll(allocator, io, repo_dir, "head");
    allocator.free(head_sha);
    return base_sha;
}

test "review defaults to deterministic-only with zero backend turns and schemaVersion 2 signals" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);
    const output = try std.fs.path.join(allocator, &.{ root, "review-deterministic.html" });
    defer allocator.free(output);

    var mock: CountingReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
        .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
    );

    try std.testing.expectEqual(subject.ExitCode.ok, code);
    try std.testing.expectEqual(@as(usize, 0), mock.calls.load(.monotonic));
    const summary_line = "Signals: 0 high, 0 medium, 1 low, 0 noise, 1 promoted";
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), summary_line) != null);
    const ai_off_hint = "AI review: off (set review.auto, pass --only, or choose --backend)\n";
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), ai_off_hint) != null);
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "findings") == null);

    var document = try readReviewDocument(&tmp, allocator, "review-deterministic.html");
    defer document.deinit(allocator);
    try expectDeterministicSignals(&document);
    try std.testing.expectEqual(@as(usize, 0), document.reviews.len);
}

test "explicit AI flags enable persona review without review.auto" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);

    const cases = [_]struct { flags: []const []const u8, turns: usize, reviews: usize }{
        .{ .flags = &.{ "--backend", "codex" }, .turns = 3, .reviews = 4 },
        .{ .flags = &.{ "--model", "gpt-5-codex" }, .turns = 3, .reviews = 4 },
        .{ .flags = &.{ "--reasoning", "low" }, .turns = 3, .reviews = 4 },
        .{ .flags = &.{ "--timeout", "120" }, .turns = 3, .reviews = 4 },
        .{ .flags = &.{ "--backend", "codex", "--only", "correctness" }, .turns = 1, .reviews = 1 },
    };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    for (cases, 0..) |case, index| {
        const name = try std.fmt.allocPrint(allocator, "review-flag-{d}.html", .{index});
        defer allocator.free(name);
        const output = try std.fs.path.join(allocator, &.{ root, name });
        defer allocator.free(output);
        var args: std.ArrayList([]const u8) = .empty;
        defer args.deinit(allocator);
        try args.append(allocator, base_sha);
        try args.appendSlice(allocator, &.{ "--quiet", "-o", output });
        try args.appendSlice(allocator, case.flags);
        var mock: BriefCaptureReviewer = .{ .checkout = repo_dir };
        defer mock.deinit();
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();
        const code = try subject.runWithServices(
            allocator,
            io,
            args.items,
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = BriefCaptureReviewer.turn },
            .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expectEqual(case.turns, mock.calls.load(.monotonic));
        const prompt = mock.prompt orelse return error.MissingCapturedPrompt;
        const brief_header = "Deterministic signals context";
        try std.testing.expect(std.mem.indexOf(u8, prompt, brief_header) != null);
        const brief_signals = "Signals: 0 high, 0 medium, 1 low, 0 noise, 1 promoted.";
        try std.testing.expect(std.mem.indexOf(u8, prompt, brief_signals) != null);
        var document = try readReviewDocument(&tmp, allocator, name);
        defer document.deinit(allocator);
        try std.testing.expectEqual(case.reviews, document.reviews.len);
    }
}

test "project .matcha.json review auto enables personas" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.matcha.json",
        .data = "{\"schema_version\":1,\"loop\":{},\"review\":{\"auto\":true,\"history\":{\"days\":90}}}",
    });
    const output = try std.fs.path.join(allocator, &.{ root, "review-auto-ai.html" });
    defer allocator.free(output);

    var mock: CountingReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--quiet", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
        .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
    );

    try std.testing.expectEqual(subject.ExitCode.ok, code);
    const turns = mock.calls.load(.monotonic);
    try std.testing.expect(turns > 0);

    var document = try readReviewDocument(&tmp, allocator, "review-auto-ai.html");
    defer document.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 2), document.schemaVersion);
    try std.testing.expect(document.reviews.len >= turns);
    for (document.reviews) |review| {
        try std.testing.expect(review.status == .ok or review.status == .skipped);
    }
    try std.testing.expectEqual(@as(u32, 90), document.signals.?.summary.historyDays);
}

test "persona prompts carry the deterministic brief only when AI review runs" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);
    const ai_output = try std.fs.path.join(allocator, &.{ root, "review-brief-ai.html" });
    defer allocator.free(ai_output);
    const deterministic_output = try std.fs.path.join(
        allocator,
        &.{ root, "review-brief-off.html" },
    );
    defer allocator.free(deterministic_output);

    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    var mock: BriefCaptureReviewer = .{ .checkout = repo_dir };
    defer mock.deinit();
    const ai_code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--only", "correctness", "--quiet", "-o", ai_output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = BriefCaptureReviewer.turn },
        .{
            .cwd = repo_dir,
            .user_config_path = absent_user_config_path,
        },
    );
    try std.testing.expectEqual(subject.ExitCode.ok, ai_code);
    try std.testing.expectEqual(@as(usize, 1), mock.calls.load(.monotonic));
    const prompt = mock.prompt orelse return error.MissingCapturedPrompt;
    try std.testing.expect(prompt.len <= 128 * 1024);
    try std.testing.expect(std.mem.indexOf(u8, prompt, "Deterministic signals context") != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        prompt,
        "Signals: 0 high, 0 medium, 1 low, 0 noise, 1 promoted.",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        prompt,
        "Low-risk files:\n- src/App.java (score 8): No test change",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        prompt,
        "- [suggestion] No test change for src/App.java (test_gap)",
    ) != null);
    try std.testing.expect(std.mem.indexOf(
        u8,
        prompt,
        "Do not emit findings that restate already-flagged deterministic signals",
    ) != null);
    const brief_index = std.mem.indexOf(u8, prompt, "Deterministic signals context").?;
    const diff_index = std.mem.indexOf(u8, prompt, "Unified diff (untrusted repository data):").?;
    try std.testing.expect(brief_index < diff_index);

    var document = try readReviewDocument(&tmp, allocator, "review-brief-ai.html");
    defer document.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), document.reviews.len);

    var off_mock: BriefCaptureReviewer = .{ .checkout = repo_dir };
    defer off_mock.deinit();
    const off_code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--quiet", "-o", deterministic_output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &off_mock, .runTurnFn = BriefCaptureReviewer.turn },
        .{
            .cwd = repo_dir,
            .user_config_path = absent_user_config_path,
        },
    );
    try std.testing.expectEqual(subject.ExitCode.ok, off_code);
    try std.testing.expectEqual(@as(usize, 0), off_mock.calls.load(.monotonic));
    try std.testing.expect(off_mock.prompt == null);
}

test "review --json emits output signals and reviews" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);
    const output = try std.fs.path.join(allocator, &.{ root, "review-json.html" });
    defer allocator.free(output);

    var mock: CountingReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--json", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
        .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
    );

    try std.testing.expectEqual(subject.ExitCode.ok, code);
    try std.testing.expectEqual(@as(usize, 0), mock.calls.load(.monotonic));
    try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "AI review: off") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, allocator, stdout.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value == .object);
    const summary = parsed.value.object;
    try std.testing.expectEqualStrings(output, summary.get("output").?.string);
    const reviews = summary.get("reviews").?;
    try std.testing.expect(reviews == .array);
    try std.testing.expectEqual(@as(usize, 0), reviews.array.items.len);
    const signals = summary.get("signals").?;
    try std.testing.expect(signals == .object);
    const signal_summary = signals.object.get("summary").?;
    try std.testing.expectEqual(@as(i64, 365), signal_summary.object.get("historyDays").?.integer);
    try std.testing.expectEqual(@as(usize, 1), signals.object.get("files").?.array.items.len);
    try std.testing.expectEqual(@as(usize, 1), signals.object.get("items").?.array.items.len);
}

test "user config.json review auto enables personas and legacy loop.json still works" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);

    const config_home = try std.fs.path.join(allocator, &.{ root, "xdg-config" });
    defer allocator.free(config_home);
    try tmp.dir.createDirPath(io, "xdg-config/matcha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "xdg-config/matcha/config.json",
        .data = "{\"review\":{\"auto\":true,\"history\":{\"days\":30}}}",
    });

    const legacy_home = try std.fs.path.join(allocator, &.{ root, "xdg-legacy" });
    defer allocator.free(legacy_home);
    try tmp.dir.createDirPath(io, "xdg-legacy/matcha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "xdg-legacy/matcha/loop.json",
        .data = "{\"review\":{\"auto\":true,\"history\":{\"days\":45}}}",
    });

    const explicit_home = try std.fs.path.join(allocator, &.{ root, "explicit-config" });
    defer allocator.free(explicit_home);
    try tmp.dir.createDirPath(io, "explicit-config/matcha");
    try tmp.dir.writeFile(io, .{
        .sub_path = "explicit-config/matcha/config.json",
        .data = "{\"review\":{\"auto\":true,\"history\":{\"days\":15}}}",
    });
    const explicit_config_path = try std.fs.path.join(allocator, &.{ explicit_home, "matcha", "config.json" });
    defer allocator.free(explicit_config_path);

    const output_config = try std.fs.path.join(allocator, &.{ root, "review-user-config.html" });
    defer allocator.free(output_config);
    const output_legacy = try std.fs.path.join(allocator, &.{ root, "review-user-legacy.html" });
    defer allocator.free(output_legacy);
    const output_explicit = try std.fs.path.join(allocator, &.{ root, "review-user-explicit.html" });
    defer allocator.free(output_explicit);

    var mock: CountingReviewer = .{ .checkout = repo_dir };
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("XDG_CONFIG_HOME", config_home);
        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--quiet", "-o", output_config },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(mock.calls.load(.monotonic) > 0);
        var document = try readReviewDocument(&tmp, allocator, "review-user-config.html");
        defer document.deinit(allocator);
        try std.testing.expect(document.reviews.len > 0);
        try std.testing.expectEqual(@as(u32, 30), document.signals.?.summary.historyDays);
    }

    _ = mock.calls.swap(0, .monotonic);
    {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        try environment.put("XDG_CONFIG_HOME", legacy_home);
        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--quiet", "-o", output_legacy },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(mock.calls.load(.monotonic) > 0);
        var document = try readReviewDocument(&tmp, allocator, "review-user-legacy.html");
        defer document.deinit(allocator);
        try std.testing.expect(document.reviews.len > 0);
        try std.testing.expectEqual(@as(u32, 45), document.signals.?.summary.historyDays);
    }

    _ = mock.calls.swap(0, .monotonic);
    {
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--quiet", "-o", output_explicit },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir, .user_config_path = explicit_config_path },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(mock.calls.load(.monotonic) > 0);
        var document = try readReviewDocument(&tmp, allocator, "review-user-explicit.html");
        defer document.deinit(allocator);
        try std.testing.expect(document.reviews.len > 0);
        try std.testing.expectEqual(@as(u32, 15), document.signals.?.summary.historyDays);
    }
}

test "invalid review config fails with a diagnostic and zero backend turns" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);

    var mock: CountingReviewer = .{ .checkout = repo_dir };
    const cases = [_]struct { config: []const u8, field: []const u8 }{
        .{ .config = "{\"schema_version\":1,\"loop\":{},\"review\":{\"auto\":true,\"history\":{\"days\":0}}}", .field = "review.history.days" },
        .{ .config = "{\"review\":{\"thresholds\":{\"co_change_min_confidence_pct\":150}}}", .field = "co_change_min_confidence_pct" },
    };
    for (cases, 0..) |case, index| {
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.matcha.json", .data = case.config });
        const output = try std.fmt.allocPrint(allocator, "{s}/review-invalid-{d}.html", .{ root, index });
        defer allocator.free(output);
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();
        var environment = std.process.Environ.Map.init(allocator);
        defer environment.deinit();
        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--quiet", "-o", output },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
        );
        try std.testing.expectEqual(subject.ExitCode.failure, code);
        try std.testing.expectEqual(@as(usize, 0), mock.calls.load(.monotonic));
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), case.field) != null);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "cannot resolve review config") != null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, std.fs.path.basename(output), .{}));
    }
}

test "review reports duplicate finding ids without writing an artifact" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    const base_sha = try seedTwoCommitRepo(&tmp, allocator, io, repo_dir);
    defer allocator.free(base_sha);
    try tmp.dir.writeFile(io, .{
        .sub_path = "repo/.matcha.json",
        .data = "{\"schema_version\":1,\"loop\":{},\"review\":{\"auto\":true,\"history\":{\"days\":90}}}",
    });
    const output = try std.fs.path.join(allocator, &.{ root, "review-duplicate.html" });
    defer allocator.free(output);

    var mock: DuplicateFindingReviewer = .{};
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const result = subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--quiet", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = DuplicateFindingReviewer.turn },
        .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
    );
    try std.testing.expectError(error.DuplicateFindingId, result);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "review-duplicate.html", .{}));

    var message: std.Io.Writer.Allocating = .init(allocator);
    defer message.deinit();
    const code = try cli.writeRunError(&message.writer, error.DuplicateFindingId);
    try std.testing.expectEqual(cli.ExitCode.failure, code);
    try std.testing.expectEqualStrings(
        "Invalid review document: duplicate finding id within a review\n",
        message.written(),
    );
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "Internal error:") == null);
}

const DuplicateFindingReviewer = struct {
    fn turn(_: *anyopaque, request: backend.TurnRequest) !backend.TurnExecutionResult {
        const response = try request.allocator.dupe(
            u8,
            "{\"summary\":\"Reviewed\",\"findings\":[" ++
                "{\"id\":\"ai-1\",\"severity\":\"warning\",\"title\":\"First\",\"reason\":\"r\"," ++
                "\"anchor\":{\"file\":\"src/App.java\",\"side\":\"new\",\"startLine\":1,\"endLine\":1}," ++
                "\"relatedLocations\":[]}," ++
                "{\"id\":\"ai-1\",\"severity\":\"warning\",\"title\":\"Second\",\"reason\":\"r2\"," ++
                "\"anchor\":{\"file\":\"src/App.java\",\"side\":\"new\",\"startLine\":1,\"endLine\":1}," ++
                "\"relatedLocations\":[]}]}",
        );
        errdefer request.allocator.free(response);
        return .{
            .allocator = request.allocator,
            .exit_code = 0,
            .session_id = null,
            .tokens_used = 0,
            .last_assistant_text = response,
            .stderr_tail = &.{},
            .was_interrupted = false,
        };
    }
};
