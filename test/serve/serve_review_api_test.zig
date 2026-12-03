const std = @import("std");
const api = @import("../../src/serve/serve_review_api.zig");
const catalog = @import("../../src/serve/serve_catalog.zig");

fn scanRoot(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(std.testing.io, &root_buf);
    return allocator.dupe(u8, root_buf[0..len]);
}

fn writeFile(tmp: *const std.testing.TmpDir, path: []const u8, bytes: []const u8) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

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

fn initTestRepo(allocator: std.mem.Allocator, io: std.Io, repo_root: []const u8) !void {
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

fn commitAll(allocator: std.mem.Allocator, io: std.Io, repo_root: []const u8, message: []const u8) ![]u8 {
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "add", "-A" });
        allocator.free(out);
    }
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "commit", "-q", "-m", message });
        allocator.free(out);
    }
    const raw = try runGit(allocator, io, repo_root, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(raw);
    return allocator.dupe(u8, std.mem.trimEnd(u8, raw, "\r\n"));
}

test "review file endpoint reads git blobs across head and base on a dirty repo" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try scanRoot(allocator, &tmp);
    defer allocator.free(root);

    try initTestRepo(allocator, io, root);
    try tmp.dir.createDirPath(io, "src");
    try writeFile(&tmp, "src/Service.java", "class Service {\n  void baseRun() {}\n}\n");
    const base_sha = try commitAll(allocator, io, root, "base");
    defer allocator.free(base_sha);

    try writeFile(&tmp, "src/Service.java", "class Service {\n  void headRun() {}\n}\n");
    try writeFile(&tmp, "src/Added.java", "class Added {}\n");
    const head_sha = try commitAll(allocator, io, root, "head");
    defer allocator.free(head_sha);

    try writeFile(&tmp, "src/Service.java", "dirty uncommitted working tree change\n");
    try writeFile(&tmp, "src/Untracked.java", "class Untracked {}\n");

    const json = try std.fmt.allocPrint(
        allocator,
        "{{\"title\":\"Review\",\"project\":\"test\",\"source\":{{\"checkoutRoot\":\"{s}\",\"headSha\":\"{s}\",\"baseSha\":\"{s}\"}},\"diff\":{{\"files\":[{{\"newPath\":\"src/Service.java\"}}]}}}}",
        .{ root, head_sha, base_sha },
    );
    defer allocator.free(json);
    const html = try std.fmt.allocPrint(allocator, "<script type=\"application/json\" id=\"review-data\">{s}</script>", .{json});
    defer allocator.free(html);
    try writeFile(&tmp, "review.html", html);

    var scanner = catalog.Scanner.init(io, root, 60, catalog.scan);
    defer scanner.stop(allocator);
    scanner.initialScan(allocator);

    var head_resp = try api.handle(allocator, io, &scanner, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java", "");
    defer head_resp.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", head_resp.status);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "\"language\":\"java\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "void headRun()") != null);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "dirty uncommitted") == null);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "\"lineCount\":3") != null);

    var base_resp = try api.handle(allocator, io, &scanner, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java&side=base", "");
    defer base_resp.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", base_resp.status);
    try std.testing.expect(std.mem.indexOf(u8, base_resp.body, "void baseRun()") != null);
    try std.testing.expect(std.mem.indexOf(u8, base_resp.body, "void headRun()") == null);

    var missing_on_base = try api.handle(allocator, io, &scanner, "GET", "/api/review/file?artifact=review.html&path=src%2FAdded.java&side=base", "");
    defer missing_on_base.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", missing_on_base.status);

    var untracked_resp = try api.handle(allocator, io, &scanner, "GET", "/api/review/file?artifact=review.html&path=src%2FUntracked.java&side=head", "");
    defer untracked_resp.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", untracked_resp.status);

    var bad_side = try api.handle(allocator, io, &scanner, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java&side=other", "");
    defer bad_side.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", bad_side.status);
}

test "review API rejects traversal and missing checkout" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try scanRoot(allocator, &tmp);
    defer allocator.free(root);
    const missing_root = try std.fs.path.join(allocator, &.{ root, "checkout-not-created" });
    defer allocator.free(missing_root);
    const json = try std.fmt.allocPrint(
        allocator,
        "{{\"title\":\"Review\",\"project\":\"test\",\"source\":{{\"checkoutRoot\":\"{s}\"}},\"diff\":{{\"files\":[]}}}}",
        .{missing_root},
    );
    defer allocator.free(json);
    const html = try std.fmt.allocPrint(allocator, "<script id=\"review-data\" type=\"application/json\">{s}</script>", .{json});
    defer allocator.free(html);
    try writeFile(&tmp, "review.html", html);

    var scanner = catalog.Scanner.init(std.testing.io, root, 60, catalog.scan);
    defer scanner.stop(allocator);
    scanner.initialScan(allocator);
    var invalid = try api.handle(allocator, std.testing.io, &scanner, "GET", "/api/review/file?artifact=review.html&path=%2E%2E%2Foutside.java", "");
    defer invalid.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", invalid.status);

    var missing_checkout = try api.handle(allocator, std.testing.io, &scanner, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java", "");
    defer missing_checkout.deinit(allocator);
    try std.testing.expectEqualStrings("409 Conflict", missing_checkout.status);

    var unknown_endpoint = try api.handle(allocator, std.testing.io, &scanner, "GET", "/api/review/status?artifact=review.html", "");
    defer unknown_endpoint.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", unknown_endpoint.status);
}

test "review API rejects unknown artifact and malformed queries" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try scanRoot(allocator, &tmp);
    defer allocator.free(root);
    var scanner = catalog.Scanner.init(std.testing.io, root, 60, catalog.scan);
    defer scanner.stop(allocator);
    scanner.initialScan(allocator);

    var missing = try api.handle(allocator, std.testing.io, &scanner, "GET", "/api/review/file?artifact=missing.html&path=x.java", "");
    defer missing.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", missing.status);

    var malformed = try api.handle(allocator, std.testing.io, &scanner, "GET", "/api/review/file?artifact=missing.html&unknown=x", "");
    defer malformed.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", malformed.status);
}

test "review revision check detects moved HEAD and staged or unstaged edits" {
    const head = "# branch.oid aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n# branch.head main\n";
    const sha = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    try std.testing.expect(api.revisionMessage(sha, head) == null);
    try std.testing.expectEqualStrings("The checkout HEAD differs from the reviewed commit", api.revisionMessage("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", head).?);
    try std.testing.expectEqualStrings("Tracked files have changed since the reviewed commit", api.revisionMessage(sha, head ++ "1 .M N... 100644 100644 100644 old new Test.java\n").?);
    try std.testing.expectEqualStrings("Tracked files have changed since the reviewed commit", api.revisionMessage(sha, head ++ "1 M. N... 100644 100644 100644 old new Test.java\n").?);
}

const discuss = @import("../../src/review/review_discuss.zig");

fn stubDiscussionCatalog(_: std.mem.Allocator, _: std.Io) !discuss.BackendCatalog {
    var entries: discuss.BackendCatalog = undefined;
    for (&entries, 0..) |*entry, index| entry.* = .{ .id = @fromBackingInt(@intCast(index)), .available = index == 0 };
    return entries;
}

fn unexpectedDiscovery(_: std.mem.Allocator, _: std.Io) !discuss.BackendCatalog {
    return error.UnexpectedDiscovery;
}

fn stubVerifiedCheckout(_: std.mem.Allocator, _: std.Io, checkout: api.Checkout, include_untracked: bool) !?[]const u8 {
    try std.testing.expect(include_untracked);
    try std.testing.expectEqualStrings("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", checkout.head_sha.?);
    try std.testing.expectEqualStrings("bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb", checkout.base_sha.?);
    return null;
}

fn stubDiscussionTurn(
    allocator: std.mem.Allocator,
    _: std.Io,
    checkout_root: []const u8,
    request: discuss.DiscussRequest,
    excerpt: ?[]const u8,
    timeout: u64,
    _: ?std.posix.fd_t,
) !discuss.DiscussResult {
    try std.testing.expect(std.fs.path.isAbsolute(checkout_root));
    try std.testing.expectEqual(discuss.turn_timeout_ns, timeout);
    try std.testing.expectEqualStrings("Why?", request.messages[0].text);
    try std.testing.expectEqualStrings("first\nsecond", excerpt.?);
    const reply = try allocator.dupe(u8, "**Checked.**");
    errdefer allocator.free(reply);
    const session = try allocator.dupe(u8, "stub-session");
    return .{ .reply = reply, .backend = request.backend, .model = request.model, .sessionId = session };
}

fn stubDiscussionTimeout(
    _: std.mem.Allocator,
    _: std.Io,
    _: []const u8,
    _: discuss.DiscussRequest,
    _: ?[]const u8,
    _: u64,
    _: ?std.posix.fd_t,
) !discuss.DiscussResult {
    return error.Timeout;
}

test "review discussion routes validate checkout and serve typed cached results" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try scanRoot(allocator, &tmp);
    defer allocator.free(root);
    const html = try std.fmt.allocPrint(
        allocator,
        "<script type=\"application/json\" id=\"review-data\">{{\"title\":\"Review\",\"project\":\"test\",\"source\":{{\"checkoutRoot\":\"{s}\",\"headSha\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"baseSha\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\"}}}}</script>",
        .{root},
    );
    defer allocator.free(html);
    try writeFile(&tmp, "review.html", html);
    try writeFile(&tmp, "source.ts", "first\nsecond\n");
    var scanner = catalog.Scanner.init(std.testing.io, root, 60, catalog.scan);
    defer scanner.stop(allocator);
    scanner.initialScan(allocator);
    var backend_cache: api.BackendCache = .{};
    defer backend_cache.deinit(allocator);
    const backends = "/api/review/backends?artifact=review.html";
    const catalog_reply = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, "GET", backends, "", .{ .cache = &backend_cache, .discover = stubDiscussionCatalog });
    defer catalog_reply.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", catalog_reply.status);
    inline for (.{ "codex", "agy", "cursor", "droid", "opencode" }) |id| {
        try std.testing.expect(std.mem.indexOf(u8, catalog_reply.body, "\"id\":\"" ++ id ++ "\"") != null);
    }
    const cached = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, "GET", backends, "", .{ .cache = &backend_cache, .discover = unexpectedDiscovery });
    defer cached.deinit(allocator);
    try std.testing.expectEqualStrings(catalog_reply.body, cached.body);

    const target = "/api/review/discuss?artifact=review.html";
    const request =
        \\{"backend":"codex","model":"example-model","title":"Retry limit","reason":"The counter is reset.","anchor":{"file":"source.ts","startLine":1,"endLine":2},"messages":[{"role":"user","text":"Why?"}]}
    ;
    const rejected = .{
        .{ target, "{bad-json", "400 Bad Request" },
        .{ target, "{\"backend\":\"unknown\",\"model\":\"example-model\",\"title\":\"Title\",\"reason\":\"Reason\",\"messages\":[{\"role\":\"user\",\"text\":\"Why?\"}]}", "400 Bad Request" },
        .{ target, "{\"backend\":\"codex\",\"model\":\"example-model\",\"title\":\"Title\",\"reason\":\"Reason\",\"messages\":[{\"role\":\"assistant\",\"text\":\"Why?\"}]}", "400 Bad Request" },
        .{ target, "{\"backend\":\"codex\",\"model\":\"example-model\",\"title\":\"Title\",\"reason\":\"Reason\",\"anchor\":{\"file\":\"../outside\",\"startLine\":1,\"endLine\":2},\"messages\":[{\"role\":\"user\",\"text\":\"Why?\"}]}", "400 Bad Request" },
        .{ "/api/review/discuss?artifact=%2E%2E%2Fhidden.html", request, "400 Bad Request" },
        .{ "/api/review/discuss?artifact=absent.html", request, "404 Not Found" },
        .{ target, request, "409 Conflict" },
    };
    inline for (rejected) |item| {
        const response = try api.handle(allocator, std.testing.io, &scanner, "POST", item[0], item[1]);
        defer response.deinit(allocator);
        try std.testing.expectEqualStrings(item[2], response.status);
        try std.testing.expect(std.mem.startsWith(u8, response.body, "{\"message\":"));
    }

    const success = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, "POST", target, request, .{
        .checkout_issue = stubVerifiedCheckout,
        .run_turn = stubDiscussionTurn,
    });
    defer success.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", success.status);
    try std.testing.expectEqualStrings("{\"reply\":\"**Checked.**\",\"backend\":\"codex\",\"model\":\"example-model\",\"sessionId\":\"stub-session\"}", success.body);

    const timeout = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, "POST", target, request, .{
        .checkout_issue = stubVerifiedCheckout,
        .run_turn = stubDiscussionTimeout,
    });
    defer timeout.deinit(allocator);
    try std.testing.expectEqualStrings("504 Gateway Timeout", timeout.status);
}
