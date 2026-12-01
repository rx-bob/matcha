const std = @import("std");
const api = @import("../../src/serve/serve_review_api.zig");
const catalog = @import("../../src/serve/serve_catalog.zig");

fn scanRoot(allocator: std.mem.Allocator, tmp: *const std.testing.TmpDir) ![]u8 {
    const cwd = try std.process.currentPathAlloc(std.testing.io, allocator);
    defer allocator.free(cwd);
    return std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
}

fn writeFile(tmp: *const std.testing.TmpDir, path: []const u8, bytes: []const u8) !void {
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = bytes });
}

test "review file endpoint returns bounded UTF-8 source" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "src");
    try writeFile(&tmp, "src/Service.java", "class Service {\n  void run() {}\n}\n");
    const root = try scanRoot(allocator, &tmp);
    defer allocator.free(root);
    const json = try std.fmt.allocPrint(
        allocator,
        "{{\"title\":\"Review\",\"project\":\"test\",\"source\":{{\"checkoutRoot\":\"{s}\"}},\"diff\":{{\"files\":[{{\"newPath\":\"src/Service.java\"}}]}}}}",
        .{root},
    );
    defer allocator.free(json);
    const html = try std.fmt.allocPrint(allocator, "<script type=\"application/json\" id=\"review-data\">{s}</script>", .{json});
    defer allocator.free(html);
    try writeFile(&tmp, "review.html", html);

    var scanner = catalog.Scanner.init(std.testing.io, root, 60, catalog.scan);
    defer scanner.stop(allocator);
    scanner.initialScan(allocator);
    var response = try api.handle(allocator, std.testing.io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java", "");
    defer response.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", response.status);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "\"language\":\"java\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "class Service") != null);
    try std.testing.expect(std.mem.indexOf(u8, response.body, "\"lineCount\":3") != null);
}

test "review API rejects traversal and reports checkout availability" {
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
    var invalid = try api.handle(allocator, std.testing.io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=%2E%2E%2Foutside.java", "");
    defer invalid.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", invalid.status);

    var status = try api.handle(allocator, std.testing.io, &scanner, null, "GET", "/api/review/status?artifact=review.html&path=src%2FService.java", "");
    defer status.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", status.status);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"available\":false") != null);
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

    var missing = try api.handle(allocator, std.testing.io, &scanner, null, "GET", "/api/review/file?artifact=missing.html&path=x.java", "");
    defer missing.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", missing.status);

    var malformed = try api.handle(allocator, std.testing.io, &scanner, null, "GET", "/api/review/file?artifact=missing.html&unknown=x", "");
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
    const catalog_reply = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, null, "GET", backends, "", .{ .cache = &backend_cache, .discover = stubDiscussionCatalog });
    defer catalog_reply.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", catalog_reply.status);
    inline for (.{ "codex", "agy", "cursor", "droid", "opencode" }) |id| {
        try std.testing.expect(std.mem.indexOf(u8, catalog_reply.body, "\"id\":\"" ++ id ++ "\"") != null);
    }
    const cached = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, null, "GET", backends, "", .{ .cache = &backend_cache, .discover = unexpectedDiscovery });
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
        const response = try api.handle(allocator, std.testing.io, &scanner, null, "POST", item[0], item[1]);
        defer response.deinit(allocator);
        try std.testing.expectEqualStrings(item[2], response.status);
        try std.testing.expect(std.mem.startsWith(u8, response.body, "{\"message\":"));
    }

    const success = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, null, "POST", target, request, .{
        .checkout_issue = stubVerifiedCheckout,
        .run_turn = stubDiscussionTurn,
    });
    defer success.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", success.status);
    try std.testing.expectEqualStrings("{\"reply\":\"**Checked.**\",\"backend\":\"codex\",\"model\":\"example-model\",\"sessionId\":\"stub-session\"}", success.body);

    const timeout = try api.handleWithDiscussion(allocator, std.testing.io, &scanner, null, "POST", target, request, .{
        .checkout_issue = stubVerifiedCheckout,
        .run_turn = stubDiscussionTimeout,
    });
    defer timeout.deinit(allocator);
    try std.testing.expectEqualStrings("504 Gateway Timeout", timeout.status);
}
