const std = @import("std");
const subject = @import("../../src/review/review.zig");
const schema = @import("../../src/review/review_schema.zig");

test "review help documents local ranges and PR links" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try subject.writeHelp(&output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "<start-commit|pr-url>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--read-only") == null);
}

test "review exit status fails when every persona fails and succeeds after one ok result" {
    const failed = [_]schema.PersonaReview{.{ .personaId = "security", .personaName = "Security", .description = "Review", .backend = "codex", .model = "model", .status = .failed, .errorMessage = "failed", .durationMs = 1, .summary = "", .findings = &.{} }};
    try std.testing.expectEqual(subject.ExitCode.failure, subject.exitCodeForReviews(&failed));
    var partial = failed;
    partial[0].status = .ok;
    try std.testing.expectEqual(subject.ExitCode.ok, subject.exitCodeForReviews(&partial));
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
