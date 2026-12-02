const std = @import("std");
const subject = @import("../../src/review/review.zig");
const cli = @import("../../src/cli.zig");
const schema = @import("../../src/review/review_schema.zig");
const signals_schema = @import("../../src/review/signals/schema.zig");
const nav_slice = @import("../../src/nav/nav_slice.zig");
const nav_store = @import("../../src/nav/nav_store.zig");
const scip_proto = @import("../../src/nav/scip_proto.zig");
const scip_runner = @import("../../src/nav/scip_runner.zig");

test "review help documents local ranges and PR links" {
    var output: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer output.deinit();
    try subject.writeHelp(&output.writer);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "<start-commit|pr-url>") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--scip") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--base-scip") != null);
    try std.testing.expect(std.mem.indexOf(u8, output.written(), "--no-index") != null);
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

const ScipProtoBuilder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *ScipProtoBuilder, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }

    fn appendVarint(self: *ScipProtoBuilder, allocator: std.mem.Allocator, value: u64) !void {
        var v = value;
        while (v >= 0x80) {
            try self.buf.append(allocator, @as(u8, @truncate(v)) | 0x80);
            v >>= 7;
        }
        try self.buf.append(allocator, @truncate(v));
    }

    fn appendInt32(self: *ScipProtoBuilder, allocator: std.mem.Allocator, value: i32) !void {
        const extended: i64 = value;
        try self.appendVarint(allocator, @bitCast(extended));
    }

    fn appendTag(self: *ScipProtoBuilder, allocator: std.mem.Allocator, field_number: u32, wire_type: scip_proto.WireType) !void {
        const tag = (@as(u64, field_number) << 3) | @backingInt(wire_type);
        try self.appendVarint(allocator, tag);
    }

    fn appendBytesField(self: *ScipProtoBuilder, allocator: std.mem.Allocator, field_number: u32, bytes: []const u8) !void {
        try self.appendTag(allocator, field_number, .length_delimited);
        try self.appendVarint(allocator, bytes.len);
        try self.buf.appendSlice(allocator, bytes);
    }

    fn appendInt32Field(self: *ScipProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: i32) !void {
        try self.appendTag(allocator, field_number, .varint);
        try self.appendInt32(allocator, value);
    }

    fn appendPackedInt32Field(self: *ScipProtoBuilder, allocator: std.mem.Allocator, field_number: u32, values: []const i32) !void {
        var inner: ScipProtoBuilder = .{};
        defer inner.deinit(allocator);
        for (values) |v| try inner.appendInt32(allocator, v);
        try self.appendBytesField(allocator, field_number, inner.buf.items);
    }
};

fn buildFixtureScipAlloc(
    allocator: std.mem.Allocator,
    app_return_expr: []const u8,
) ![]u8 {
    _ = app_return_expr;
    const sym_answer = "scip-java maven com.example app 1.0.0 com/example/Shared#answer().";

    var occ_def: ScipProtoBuilder = .{};
    defer occ_def.deinit(allocator);
    try occ_def.appendPackedInt32Field(allocator, 1, &.{ 0, 26, 32 });
    try occ_def.appendBytesField(allocator, 2, sym_answer);
    try occ_def.appendInt32Field(allocator, 3, scip_proto.SymbolRole.definition);

    var sig_doc: ScipProtoBuilder = .{};
    defer sig_doc.deinit(allocator);
    try sig_doc.appendBytesField(allocator, 4, "java");
    try sig_doc.appendBytesField(allocator, 5, "static int answer()");

    var sym_info: ScipProtoBuilder = .{};
    defer sym_info.deinit(allocator);
    try sym_info.appendBytesField(allocator, 1, sym_answer);
    try sym_info.appendBytesField(allocator, 3, "Returns the answer.");
    try sym_info.appendBytesField(allocator, 7, "answer");
    try sym_info.appendBytesField(allocator, 8, sig_doc.buf.items);

    var doc_shared: ScipProtoBuilder = .{};
    defer doc_shared.deinit(allocator);
    try doc_shared.appendBytesField(allocator, 1, "src/Shared.java");
    try doc_shared.appendBytesField(allocator, 4, "java");
    try doc_shared.appendBytesField(allocator, 2, occ_def.buf.items);
    try doc_shared.appendBytesField(allocator, 3, sym_info.buf.items);

    var occ_ref: ScipProtoBuilder = .{};
    defer occ_ref.deinit(allocator);
    try occ_ref.appendPackedInt32Field(allocator, 1, &.{ 0, 35, 41 });
    try occ_ref.appendBytesField(allocator, 2, sym_answer);
    try occ_ref.appendInt32Field(allocator, 3, scip_proto.SymbolRole.read_access);

    var doc_app: ScipProtoBuilder = .{};
    defer doc_app.deinit(allocator);
    try doc_app.appendBytesField(allocator, 1, "src/App.java");
    try doc_app.appendBytesField(allocator, 4, "java");
    try doc_app.appendBytesField(allocator, 2, occ_ref.buf.items);

    var index_pb: ScipProtoBuilder = .{};
    errdefer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc_shared.buf.items);
    try index_pb.appendBytesField(allocator, 2, doc_app.buf.items);
    return index_pb.buf.toOwnedSlice(allocator);
}

fn extractNavData(html: []const u8) ?[]const u8 {
    const marker = "<script type=\"application/gzip+base64\" id=\"nav-data\">";
    const start_idx = std.mem.indexOf(u8, html, marker) orelse return null;
    const content_start = start_idx + marker.len;
    const end_idx = std.mem.indexOfPos(u8, html, content_start, "</script>") orelse return null;
    return html[content_start..end_idx];
}

test "review returns usage on conflicting --no-index and --scip flags" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ "HEAD~1", "--no-index", "--scip", "head.scip" },
        &stdout.writer,
        &stderr.writer,
        &environment,
        null,
        .{},
    );
    try std.testing.expectEqual(subject.ExitCode.usage, code);
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "ConflictingIndexOptions") != null);
    try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "--no-index") != null);
}

test "review embeds dual-side scip nav-data and caches full snapshots for serve" {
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

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/Shared.java", .data = "class Shared { static int answer() { return 42; } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int run() { return Shared.answer(); } }\n" });
    const base_sha = try commitAll(allocator, io, repo_dir, "base");
    defer allocator.free(base_sha);

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int run() { return Shared.answer() + 1; } }\n" });
    const head_sha = try commitAll(allocator, io, repo_dir, "head");
    defer allocator.free(head_sha);

    const base_scip_bytes = try buildFixtureScipAlloc(allocator, "Shared.answer()");
    defer allocator.free(base_scip_bytes);
    const head_scip_bytes = try buildFixtureScipAlloc(allocator, "Shared.answer() + 1");
    defer allocator.free(head_scip_bytes);

    try tmp.dir.writeFile(io, .{ .sub_path = "base.scip", .data = base_scip_bytes });
    try tmp.dir.writeFile(io, .{ .sub_path = "head.scip", .data = head_scip_bytes });
    const base_scip_path = try std.fs.path.join(allocator, &.{ root, "base.scip" });
    defer allocator.free(base_scip_path);
    const head_scip_path = try std.fs.path.join(allocator, &.{ root, "head.scip" });
    defer allocator.free(head_scip_path);

    const xdg_cache = try std.fs.path.join(allocator, &.{ root, "xdg-cache" });
    defer allocator.free(xdg_cache);
    const output = try std.fs.path.join(allocator, &.{ root, "review.html" });
    defer allocator.free(output);

    var mock: MockReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    try environment.put("XDG_CACHE_HOME", xdg_cache);

    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--scip", head_scip_path, "--base-scip", base_scip_path, "--backend", "codex", "--only", "correctness", "--quiet", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = MockReviewer.turn },
        .{ .cwd = repo_dir, .user_config_path = absent_user_config_path },
    );
    try std.testing.expectEqual(subject.ExitCode.ok, code);

    const html = try tmp.dir.readFileAlloc(io, "review.html", allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);

    const nav_b64 = extractNavData(html) orelse return error.MissingNavData;
    var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, nav_b64);
    defer bundle.deinit(allocator);

    try std.testing.expect(bundle.head != null);
    try std.testing.expect(bundle.base != null);
    try std.testing.expectEqual(@as(usize, 3), bundle.blobs.len);

    const head_def = try bundle.head.?.definition(allocator, "src/App.java", 1, 36);
    defer head_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), head_def.locations.len);
    try std.testing.expectEqualStrings("src/Shared.java", head_def.locations[0].path);

    const base_def = try bundle.base.?.definition(allocator, "src/App.java", 1, 36);
    defer base_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), base_def.locations.len);
    try std.testing.expectEqualStrings("src/Shared.java", base_def.locations[0].path);

    const scip_cache_root = try std.fs.path.join(allocator, &.{ xdg_cache, "matcha", "scip" });
    defer allocator.free(scip_cache_root);

    var store = try nav_store.Store.init(allocator, io, scip_cache_root);
    defer store.deinit();

    const dual_status = try store.status(repo_dir, head_sha, base_sha);
    try std.testing.expect(dual_status.head.available and dual_status.head.has_nav_json);
    try std.testing.expect(dual_status.base.available and dual_status.base.has_nav_json);

    const served_hover = (try store.hover(allocator, repo_dir, head_sha, "src/App.java", 1, 36)).?;
    defer served_hover.deinit(allocator);
    try std.testing.expect(served_hover.found);
    try std.testing.expectEqualStrings("answer", served_hover.symbol_name);
}

test "review --no-index omits nav-data and skips scip caching" {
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
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int x; }\n" });
    const head_sha = try commitAll(allocator, io, repo_dir, "head");
    defer allocator.free(head_sha);

    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
    const output = try std.fs.path.join(allocator, &.{ root, "review-noindex.html" });
    defer allocator.free(output);

    var mock: MockReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();
    var stdout: std.Io.Writer.Allocating = .init(allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(allocator);
    defer stderr.deinit();

    const code = try subject.runWithServices(
        allocator,
        io,
        &.{ base_sha, "--no-index", "--backend", "codex", "--only", "correctness", "--quiet", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = MockReviewer.turn },
        .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
    );
    try std.testing.expectEqual(subject.ExitCode.ok, code);

    const html = try tmp.dir.readFileAlloc(io, "review-noindex.html", allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);
    try std.testing.expect(extractNavData(html) == null);

    var store = try nav_store.Store.init(allocator, io, nav_cache);
    defer store.deinit();
    const status = try store.status(repo_dir, head_sha, base_sha);
    try std.testing.expect(!status.head.available and !status.base.available);
}

test "review soft-degrades with warning on corrupt or missing scip files" {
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

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/Shared.java", .data = "class Shared { static int answer() { return 42; } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int run() { return Shared.answer(); } }\n" });
    const base_sha = try commitAll(allocator, io, repo_dir, "base");
    defer allocator.free(base_sha);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int run() { return Shared.answer() + 1; } }\n" });
    const head_sha = try commitAll(allocator, io, repo_dir, "head");
    defer allocator.free(head_sha);

    try tmp.dir.writeFile(io, .{ .sub_path = "corrupt.scip", .data = &.{ 0xff, 0xff, 0xff, 0xff, 0x7f } });
    const corrupt_scip = try std.fs.path.join(allocator, &.{ root, "corrupt.scip" });
    defer allocator.free(corrupt_scip);
    const missing_scip = try std.fs.path.join(allocator, &.{ root, "missing.scip" });
    defer allocator.free(missing_scip);

    const head_scip_bytes = try buildFixtureScipAlloc(allocator, "Shared.answer() + 1");
    defer allocator.free(head_scip_bytes);
    try tmp.dir.writeFile(io, .{ .sub_path = "valid-head.scip", .data = head_scip_bytes });
    const valid_head_scip = try std.fs.path.join(allocator, &.{ root, "valid-head.scip" });
    defer allocator.free(valid_head_scip);

    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);

    var mock: MockReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();

    {
        const out_both_bad = try std.fs.path.join(allocator, &.{ root, "review-bad.html" });
        defer allocator.free(out_both_bad);
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();

        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--scip", corrupt_scip, "--base-scip", missing_scip, "--backend", "codex", "--only", "correctness", "--quiet", "-o", out_both_bad },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = MockReviewer.turn },
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "warning:") != null);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "head SCIP") != null);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "base SCIP") != null);

        const html = try tmp.dir.readFileAlloc(io, "review-bad.html", allocator, .limited(32 * 1024 * 1024));
        defer allocator.free(html);
        try std.testing.expect(extractNavData(html) == null);
    }

    {
        const out_partial = try std.fs.path.join(allocator, &.{ root, "review-partial.html" });
        defer allocator.free(out_partial);
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();

        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--scip", valid_head_scip, "--base-scip", corrupt_scip, "--backend", "codex", "--only", "correctness", "--quiet", "-o", out_partial },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = MockReviewer.turn },
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "base SCIP") != null);

        const html = try tmp.dir.readFileAlloc(io, "review-partial.html", allocator, .limited(32 * 1024 * 1024));
        defer allocator.free(html);
        const nav_b64 = extractNavData(html) orelse return error.MissingNavData;
        var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, nav_b64);
        defer bundle.deinit(allocator);
        try std.testing.expect(bundle.head != null);
        try std.testing.expect(bundle.base == null);
    }
}

const StubAutoScipRunner = struct {
    calls: usize = 0,
    saw_head_marker: bool = false,
    saw_base_marker: bool = false,
    fail_on_base: bool = false,
    missing_binary: bool = false,
    base_marker: []const u8,
    head_marker: []const u8,

    fn runner(self: *StubAutoScipRunner) scip_runner.ProcessRunner {
        return .{
            .context = self,
            .runFn = run,
        };
    }

    fn run(context: *anyopaque, request: scip_runner.ProcessRequest) !scip_runner.ProcessResult {
        const self: *StubAutoScipRunner = @ptrCast(@alignCast(context));
        self.calls += 1;
        if (self.missing_binary) {
            return .{ .status = .missing_binary };
        }
        const app_path = try std.fs.path.join(request.allocator, &.{ request.cwd, "src", "App.java" });
        defer request.allocator.free(app_path);
        const app_bytes = try std.Io.Dir.cwd().readFileAlloc(request.io, app_path, request.allocator, .limited(64 * 1024));
        defer request.allocator.free(app_bytes);

        if (std.mem.indexOf(u8, app_bytes, self.base_marker) != null) {
            self.saw_base_marker = true;
            if (self.fail_on_base) {
                return .{
                    .status = .failed,
                    .exit_code = 1,
                    .stderr_tail = try request.allocator.dupe(u8, "base indexing failed"),
                };
            }
        } else if (std.mem.indexOf(u8, app_bytes, self.head_marker) != null) {
            self.saw_head_marker = true;
        }

        const scip_bytes = try buildFixtureScipAlloc(request.allocator, "Shared.answer()");
        defer request.allocator.free(scip_bytes);
        const out_file = try std.Io.Dir.cwd().createFile(request.io, request.output_path, .{ .truncate = true, .permissions = .fromMode(0o644) });
        defer out_file.close(request.io);
        try out_file.writeStreamingAll(request.io, scip_bytes);
        return .{ .status = .ok, .exit_code = 0 };
    }
};

test "review auto-indexes baseSha and headSha, reuses cache, and soft-degrades partially" {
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

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/pom.xml", .data = "<project/>\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/Shared.java", .data = "class Shared { static int answer() { return 42; } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int run() { return Shared.answer(); } }\n" });
    const base_sha = try commitAll(allocator, io, repo_dir, "base");
    defer allocator.free(base_sha);

    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int run() { return Shared.answer() + 99; } }\n" });
    const head_sha = try commitAll(allocator, io, repo_dir, "head");
    defer allocator.free(head_sha);

    const cache_root = try std.fs.path.join(allocator, &.{ root, "cache" });
    defer allocator.free(cache_root);
    const nav_cache = try std.fs.path.join(allocator, &.{ cache_root, "scip" });
    defer allocator.free(nav_cache);

    var mock: MockReviewer = .{ .checkout = repo_dir };
    var environment = std.process.Environ.Map.init(allocator);
    defer environment.deinit();

    {
        const out_auto = try std.fs.path.join(allocator, &.{ root, "review-auto.html" });
        defer allocator.free(out_auto);
        var stub: StubAutoScipRunner = .{
            .base_marker = "return Shared.answer();",
            .head_marker = "return Shared.answer() + 99;",
        };
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();

        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--backend", "codex", "--only", "correctness", "--quiet", "-o", out_auto },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = MockReviewer.turn },
            .{
                .cwd = repo_dir,
                .cache_root = cache_root,
                .nav_cache_root = nav_cache,
                .user_config_path = absent_user_config_path,
                .scip_process_runner = stub.runner(),
            },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expectEqual(@as(usize, 2), stub.calls);
        try std.testing.expect(stub.saw_head_marker);
        try std.testing.expect(stub.saw_base_marker);

        const html = try tmp.dir.readFileAlloc(io, "review-auto.html", allocator, .limited(32 * 1024 * 1024));
        defer allocator.free(html);
        const nav_b64 = extractNavData(html) orelse return error.MissingNavData;
        var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, nav_b64);
        defer bundle.deinit(allocator);
        try std.testing.expect(bundle.head != null);
        try std.testing.expect(bundle.base != null);

        const head_def = try bundle.head.?.definition(allocator, "src/App.java", 1, 36);
        defer head_def.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), head_def.locations.len);
        const base_def = try bundle.base.?.definition(allocator, "src/App.java", 1, 36);
        defer base_def.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), base_def.locations.len);
    }

    {
        const out_cached = try std.fs.path.join(allocator, &.{ root, "review-cached.html" });
        defer allocator.free(out_cached);
        var stub_cached: StubAutoScipRunner = .{
            .base_marker = "return Shared.answer();",
            .head_marker = "return Shared.answer() + 99;",
        };
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();

        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--backend", "codex", "--only", "correctness", "--quiet", "-o", out_cached },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = MockReviewer.turn },
            .{
                .cwd = repo_dir,
                .cache_root = cache_root,
                .nav_cache_root = nav_cache,
                .user_config_path = absent_user_config_path,
                .scip_process_runner = stub_cached.runner(),
            },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expectEqual(@as(usize, 0), stub_cached.calls);
    }

    {
        const nav_cache_partial = try std.fs.path.join(allocator, &.{ root, "scip-partial" });
        defer allocator.free(nav_cache_partial);
        const out_partial = try std.fs.path.join(allocator, &.{ root, "review-auto-partial.html" });
        defer allocator.free(out_partial);
        var stub_partial: StubAutoScipRunner = .{
            .base_marker = "return Shared.answer();",
            .head_marker = "return Shared.answer() + 99;",
            .fail_on_base = true,
        };
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();

        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--backend", "codex", "--only", "correctness", "--quiet", "-o", out_partial },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = MockReviewer.turn },
            .{
                .cwd = repo_dir,
                .cache_root = cache_root,
                .nav_cache_root = nav_cache_partial,
                .user_config_path = absent_user_config_path,
                .scip_process_runner = stub_partial.runner(),
            },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "base SCIP indexing skipped") != null);

        const html = try tmp.dir.readFileAlloc(io, "review-auto-partial.html", allocator, .limited(32 * 1024 * 1024));
        defer allocator.free(html);
        const nav_b64 = extractNavData(html) orelse return error.MissingNavData;
        var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, nav_b64);
        defer bundle.deinit(allocator);
        try std.testing.expect(bundle.head != null);
        try std.testing.expect(bundle.base == null);
    }

    {
        const nav_cache_missing = try std.fs.path.join(allocator, &.{ root, "scip-missing" });
        defer allocator.free(nav_cache_missing);
        const out_missing = try std.fs.path.join(allocator, &.{ root, "review-auto-missing.html" });
        defer allocator.free(out_missing);
        var stub_missing: StubAutoScipRunner = .{
            .base_marker = "return Shared.answer();",
            .head_marker = "return Shared.answer() + 99;",
            .missing_binary = true,
        };
        var stdout: std.Io.Writer.Allocating = .init(allocator);
        defer stdout.deinit();
        var stderr: std.Io.Writer.Allocating = .init(allocator);
        defer stderr.deinit();

        const code = try subject.runWithServices(
            allocator,
            io,
            &.{ base_sha, "--backend", "codex", "--only", "correctness", "--quiet", "-o", out_missing },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = MockReviewer.turn },
            .{
                .cwd = repo_dir,
                .cache_root = cache_root,
                .nav_cache_root = nav_cache_missing,
                .user_config_path = absent_user_config_path,
                .scip_process_runner = stub_missing.runner(),
            },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, stderr.written(), "missing_indexer") != null);

        const html = try tmp.dir.readFileAlloc(io, "review-auto-missing.html", allocator, .limited(32 * 1024 * 1024));
        defer allocator.free(html);
        try std.testing.expect(extractNavData(html) == null);
    }

    var store = try nav_store.Store.init(allocator, io, nav_cache);
    defer store.deinit();
    const before_clean = try store.status(repo_dir, head_sha, base_sha);
    try std.testing.expect(before_clean.head.available and before_clean.base.available);

    const base_wt_path = try worktree.cachePathForShaAlloc(allocator, cache_root, repo_dir, base_sha);
    defer allocator.free(base_wt_path);
    try std.Io.Dir.accessAbsolute(io, base_wt_path, .{});

    {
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
                .nav_cache_root = nav_cache,
            },
        );
        try std.testing.expectEqual(subject.ExitCode.ok, code);
        try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "1 cached review worktrees") != null);
        try std.testing.expect(std.mem.indexOf(u8, stdout.written(), "1 cached SCIP index directories") != null);
    }

    const after_clean = try store.status(repo_dir, head_sha, base_sha);
    try std.testing.expect(!after_clean.head.available and !after_clean.base.available);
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
    try std.testing.expectEqual(@as(usize, 0), signals.files[0].changedSymbols.len);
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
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
        &.{ base_sha, "--no-index", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
        .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);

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
        try args.appendSlice(allocator, &.{ "--no-index", "--quiet", "-o", output });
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
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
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

test "review indexes each side once when signals and embedded nav run together" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try tmp.dir.realPath(io, &root_buffer)];
    const repo_dir = try std.fs.path.join(allocator, &.{ root, "repo" });
    defer allocator.free(repo_dir);
    try tmp.dir.createDirPath(io, "repo/src");
    try initGitRepo(allocator, io, repo_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/pom.xml", .data = "<project/>\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App {}\n" });
    const base_sha = try commitAll(allocator, io, repo_dir, "base");
    defer allocator.free(base_sha);
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/src/App.java", .data = "class App { int total; }\n" });
    const head_sha = try commitAll(allocator, io, repo_dir, "head");
    allocator.free(head_sha);
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
    const worktree_cache = try std.fs.path.join(allocator, &.{ root, "worktree-cache" });
    defer allocator.free(worktree_cache);
    const output = try std.fs.path.join(allocator, &.{ root, "review-signals-nav.html" });
    defer allocator.free(output);

    var stub: StubAutoScipRunner = .{
        .base_marker = "class App {}",
        .head_marker = "class App { int total; }",
    };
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
        null,
        .{
            .cwd = repo_dir,
            .cache_root = worktree_cache,
            .nav_cache_root = nav_cache,
            .user_config_path = absent_user_config_path,
            .scip_process_runner = stub.runner(),
        },
    );

    try std.testing.expectEqual(subject.ExitCode.ok, code);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);
    try std.testing.expect(stub.saw_head_marker);
    try std.testing.expect(stub.saw_base_marker);

    const html = try tmp.dir.readFileAlloc(io, "review-signals-nav.html", allocator, .limited(32 * 1024 * 1024));
    defer allocator.free(html);
    try std.testing.expect(extractNavData(html) != null);

    var document = try readReviewDocument(&tmp, allocator, "review-signals-nav.html");
    defer document.deinit(allocator);
    try expectDeterministicSignals(&document);
    try std.testing.expectEqual(@as(usize, 0), document.reviews.len);

    var store = try nav_store.Store.init(allocator, io, nav_cache);
    defer store.deinit();
    const status = try store.status(repo_dir, document.source.headSha, document.source.baseSha);
    try std.testing.expect(status.head.available and status.base.available);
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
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
        &.{ base_sha, "--no-index", "--quiet", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
        .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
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
        &.{ base_sha, "--no-index", "--only", "correctness", "--quiet", "-o", ai_output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = BriefCaptureReviewer.turn },
        .{
            .cwd = repo_dir,
            .nav_cache_root = nav_cache,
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
        &.{ base_sha, "--no-index", "--quiet", "-o", deterministic_output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &off_mock, .runTurnFn = BriefCaptureReviewer.turn },
        .{
            .cwd = repo_dir,
            .nav_cache_root = nav_cache,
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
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
        &.{ base_sha, "--no-index", "--json", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
        .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);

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
            &.{ base_sha, "--no-index", "--quiet", "-o", output_config },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache },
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
            &.{ base_sha, "--no-index", "--quiet", "-o", output_legacy },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache },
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
            &.{ base_sha, "--no-index", "--quiet", "-o", output_explicit },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = explicit_config_path },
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);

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
            &.{ base_sha, "--no-index", "--quiet", "-o", output },
            &stdout.writer,
            &stderr.writer,
            &environment,
            .{ .context = &mock, .runTurnFn = CountingReviewer.turn },
            .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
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
    const nav_cache = try std.fs.path.join(allocator, &.{ root, "nav-cache" });
    defer allocator.free(nav_cache);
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
        &.{ base_sha, "--no-index", "--quiet", "-o", output },
        &stdout.writer,
        &stderr.writer,
        &environment,
        .{ .context = &mock, .runTurnFn = DuplicateFindingReviewer.turn },
        .{ .cwd = repo_dir, .nav_cache_root = nav_cache, .user_config_path = absent_user_config_path },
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
