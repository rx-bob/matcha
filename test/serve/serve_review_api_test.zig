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
    var response = try api.handle(allocator, std.testing.io, &scanner, null, "/api/review/file?artifact=review.html&path=src%2FService.java");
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
    var invalid = try api.handle(allocator, std.testing.io, &scanner, null, "/api/review/file?artifact=review.html&path=%2E%2E%2Foutside.java");
    defer invalid.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", invalid.status);

    var status = try api.handle(allocator, std.testing.io, &scanner, null, "/api/review/status?artifact=review.html&path=src%2FService.java");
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

    var missing = try api.handle(allocator, std.testing.io, &scanner, null, "/api/review/file?artifact=missing.html&path=x.java");
    defer missing.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", missing.status);

    var malformed = try api.handle(allocator, std.testing.io, &scanner, null, "/api/review/file?artifact=missing.html&unknown=x");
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
