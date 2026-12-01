const std = @import("std");
const api = @import("../../src/serve/serve_review_api.zig");
const catalog = @import("../../src/serve/serve_catalog.zig");
const nav = @import("../../src/nav/nav_index.zig");
const nav_store = @import("../../src/nav/nav_store.zig");
const scip_proto = @import("../../src/nav/scip_proto.zig");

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

const ProtoBuilder = struct {
    buf: std.ArrayList(u8) = .empty,

    fn deinit(self: *ProtoBuilder, allocator: std.mem.Allocator) void {
        self.buf.deinit(allocator);
    }

    fn appendVarint(self: *ProtoBuilder, allocator: std.mem.Allocator, value: u64) !void {
        var v = value;
        while (v >= 0x80) {
            try self.buf.append(allocator, @as(u8, @truncate(v)) | 0x80);
            v >>= 7;
        }
        try self.buf.append(allocator, @truncate(v));
    }

    fn appendInt32(self: *ProtoBuilder, allocator: std.mem.Allocator, value: i32) !void {
        const extended: i64 = value;
        try self.appendVarint(allocator, @bitCast(extended));
    }

    fn appendTag(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, wire_type: scip_proto.WireType) !void {
        const tag = (@as(u64, field_number) << 3) | @backingInt(wire_type);
        try self.appendVarint(allocator, tag);
    }

    fn appendBytesField(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, bytes: []const u8) !void {
        try self.appendTag(allocator, field_number, .length_delimited);
        try self.appendVarint(allocator, bytes.len);
        try self.buf.appendSlice(allocator, bytes);
    }

    fn appendInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, value: i32) !void {
        try self.appendTag(allocator, field_number, .varint);
        try self.appendInt32(allocator, value);
    }

    fn appendPackedInt32Field(self: *ProtoBuilder, allocator: std.mem.Allocator, field_number: u32, values: []const i32) !void {
        var inner: ProtoBuilder = .{};
        defer inner.deinit(allocator);
        for (values) |v| try inner.appendInt32(allocator, v);
        try self.appendBytesField(allocator, field_number, inner.buf.items);
    }
};

fn buildHeadScipFixture(allocator: std.mem.Allocator) ![]u8 {
    const internal_sym = "scip-java maven com.example app 1.0.0 com/example/Service#run().";
    const external_sym = "scip-java maven jdk 21 java/util/List#size().";

    var def_occ: ProtoBuilder = .{};
    defer def_occ.deinit(allocator);
    try def_occ.appendPackedInt32Field(allocator, 1, &.{ 1, 7, 10 });
    try def_occ.appendBytesField(allocator, 2, internal_sym);
    try def_occ.appendInt32Field(allocator, 3, scip_proto.SymbolRole.definition);

    var internal_sig_doc: ProtoBuilder = .{};
    defer internal_sig_doc.deinit(allocator);
    try internal_sig_doc.appendBytesField(allocator, 5, "void run()");

    var internal_info: ProtoBuilder = .{};
    defer internal_info.deinit(allocator);
    try internal_info.appendBytesField(allocator, 1, internal_sym);
    try internal_info.appendBytesField(allocator, 3, "Runs head service.");
    try internal_info.appendBytesField(allocator, 7, "run");
    try internal_info.appendBytesField(allocator, 8, internal_sig_doc.buf.items);

    var service_doc: ProtoBuilder = .{};
    defer service_doc.deinit(allocator);
    try service_doc.appendBytesField(allocator, 1, "src/Service.java");
    try service_doc.appendBytesField(allocator, 2, def_occ.buf.items);
    try service_doc.appendBytesField(allocator, 3, internal_info.buf.items);
    try service_doc.appendBytesField(allocator, 4, "java");

    var caller_internal_ref: ProtoBuilder = .{};
    defer caller_internal_ref.deinit(allocator);
    try caller_internal_ref.appendPackedInt32Field(allocator, 1, &.{ 2, 12, 15 });
    try caller_internal_ref.appendBytesField(allocator, 2, internal_sym);
    try caller_internal_ref.appendInt32Field(allocator, 3, scip_proto.SymbolRole.read_access);

    var caller_external_ref: ProtoBuilder = .{};
    defer caller_external_ref.deinit(allocator);
    try caller_external_ref.appendPackedInt32Field(allocator, 1, &.{ 3, 10, 14 });
    try caller_external_ref.appendBytesField(allocator, 2, external_sym);
    try caller_external_ref.appendInt32Field(allocator, 3, scip_proto.SymbolRole.read_access);

    var caller_doc: ProtoBuilder = .{};
    defer caller_doc.deinit(allocator);
    try caller_doc.appendBytesField(allocator, 1, "src/Caller.java");
    try caller_doc.appendBytesField(allocator, 2, caller_internal_ref.buf.items);
    try caller_doc.appendBytesField(allocator, 2, caller_external_ref.buf.items);
    try caller_doc.appendBytesField(allocator, 4, "java");

    var ext_sig_doc: ProtoBuilder = .{};
    defer ext_sig_doc.deinit(allocator);
    try ext_sig_doc.appendBytesField(allocator, 5, "int size()");

    var external_info: ProtoBuilder = .{};
    defer external_info.deinit(allocator);
    try external_info.appendBytesField(allocator, 1, external_sym);
    try external_info.appendBytesField(allocator, 3, "Returns the number of elements in this list.");
    try external_info.appendBytesField(allocator, 7, "size");
    try external_info.appendBytesField(allocator, 8, ext_sig_doc.buf.items);

    var index_pb: ProtoBuilder = .{};
    errdefer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, service_doc.buf.items);
    try index_pb.appendBytesField(allocator, 2, caller_doc.buf.items);
    try index_pb.appendBytesField(allocator, 3, external_info.buf.items);
    return index_pb.buf.toOwnedSlice(allocator);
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

    var head_resp = try api.handle(allocator, io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java", "");
    defer head_resp.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", head_resp.status);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "\"language\":\"java\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "void headRun()") != null);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "dirty uncommitted") == null);
    try std.testing.expect(std.mem.indexOf(u8, head_resp.body, "\"lineCount\":3") != null);

    var base_resp = try api.handle(allocator, io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java&side=base", "");
    defer base_resp.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", base_resp.status);
    try std.testing.expect(std.mem.indexOf(u8, base_resp.body, "void baseRun()") != null);
    try std.testing.expect(std.mem.indexOf(u8, base_resp.body, "void headRun()") == null);

    var missing_on_base = try api.handle(allocator, io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=src%2FAdded.java&side=base", "");
    defer missing_on_base.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", missing_on_base.status);

    var untracked_resp = try api.handle(allocator, io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=src%2FUntracked.java&side=head", "");
    defer untracked_resp.deinit(allocator);
    try std.testing.expectEqualStrings("404 Not Found", untracked_resp.status);

    var bad_side = try api.handle(allocator, io, &scanner, null, "GET", "/api/review/file?artifact=review.html&path=src%2FService.java&side=other", "");
    defer bad_side.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", bad_side.status);
}

test "review nav endpoints serve SCIP def, refs, hover, external hover, and missing side on dirty git repo" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_root = try scanRoot(allocator, &tmp);
    defer allocator.free(tmp_root);

    try tmp.dir.createDirPath(io, "repo/src");
    try tmp.dir.createDirPath(io, "cache");
    const repo_root = try std.fs.path.join(allocator, &.{ tmp_root, "repo" });
    defer allocator.free(repo_root);
    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);

    try initTestRepo(allocator, io, repo_root);
    try writeFile(&tmp, "repo/src/Service.java", "class Service {\n  void run() {}\n}\n");
    const base_sha = try commitAll(allocator, io, repo_root, "base");
    defer allocator.free(base_sha);

    try writeFile(&tmp, "repo/src/Service.java", "class Service {\n  void run() {}\n}\n");
    try writeFile(&tmp, "repo/src/Caller.java", "class Caller {\n  void call(Service s, java.util.List items) {\n    s.run();\n    items.size();\n  }\n}\n");
    const head_sha = try commitAll(allocator, io, repo_root, "head");
    defer allocator.free(head_sha);

    try writeFile(&tmp, "repo/src/Service.java", "dirty change\n");

    const head_scip_dir = try nav_store.cacheDirAlloc(allocator, cache_root, repo_root, head_sha);
    defer allocator.free(head_scip_dir);
    {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, head_scip_dir, .{ .permissions = .fromMode(0o700) });
        defer dir.close(io);
        const scip_bytes = try buildHeadScipFixture(allocator);
        defer allocator.free(scip_bytes);
        try dir.writeFile(io, .{ .sub_path = nav_store.scip_file_name, .data = scip_bytes });
    }

    const json = try std.fmt.allocPrint(
        allocator,
        "{{\"title\":\"Review\",\"project\":\"test\",\"source\":{{\"checkoutRoot\":\"{s}\",\"headSha\":\"{s}\",\"baseSha\":\"{s}\"}},\"diff\":{{\"files\":[{{\"newPath\":\"src/Caller.java\"}}]}}}}",
        .{ repo_root, head_sha, base_sha },
    );
    defer allocator.free(json);
    const html = try std.fmt.allocPrint(allocator, "<script type=\"application/json\" id=\"review-data\">{s}</script>", .{json});
    defer allocator.free(html);
    try writeFile(&tmp, "review.html", html);

    var scanner = catalog.Scanner.init(io, tmp_root, 60, catalog.scan);
    defer scanner.stop(allocator);
    scanner.initialScan(allocator);

    var store = try nav_store.Store.init(allocator, io, cache_root);
    defer store.deinit();

    var status = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/status?artifact=review.html", "");
    defer status.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", status.status);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"available\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"headReady\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"baseReady\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"nav\":{\"state\":\"ready\"") != null);

    var base_status = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/status?artifact=review.html&side=base", "");
    defer base_status.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", base_status.status);
    try std.testing.expect(std.mem.indexOf(u8, base_status.body, "\"nav\":{\"state\":\"unavailable\"") != null);

    var def_head = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/definition?artifact=review.html&path=src%2FCaller.java&line=3&col=13&side=head", "");
    defer def_head.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", def_head.status);
    try std.testing.expect(std.mem.indexOf(u8, def_head.body, "\"state\":\"ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, def_head.body, "\"path\":\"src/Service.java\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, def_head.body, "\"startLine\":2") != null);
    try std.testing.expect(std.mem.indexOf(u8, def_head.body, "\"external\":false") != null);

    var refs_head = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/references?artifact=review.html&path=src%2FService.java&line=2&col=8", "");
    defer refs_head.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", refs_head.status);
    try std.testing.expect(std.mem.indexOf(u8, refs_head.body, "\"state\":\"ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, refs_head.body, "\"path\":\"src/Service.java\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, refs_head.body, "\"path\":\"src/Caller.java\"") != null);

    var hover_int = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/hover?artifact=review.html&path=src%2FCaller.java&line=3&col=13", "");
    defer hover_int.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", hover_int.status);
    try std.testing.expect(std.mem.indexOf(u8, hover_int.body, "\"state\":\"ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover_int.body, "\"external\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover_int.body, "Runs head service.") != null);

    var hover_ext = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/hover?artifact=review.html&path=src%2FCaller.java&line=4&col=11", "");
    defer hover_ext.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", hover_ext.status);
    try std.testing.expect(std.mem.indexOf(u8, hover_ext.body, "\"state\":\"ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover_ext.body, "\"external\":true") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover_ext.body, "Returns the number of elements in this list.") != null);

    var def_ext = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/definition?artifact=review.html&path=src%2FCaller.java&line=4&col=11", "");
    defer def_ext.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", def_ext.status);
    try std.testing.expect(std.mem.indexOf(u8, def_ext.body, "\"state\":\"ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, def_ext.body, "\"locations\":[]") != null);

    var def_base_missing = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/definition?artifact=review.html&path=src%2FService.java&line=2&col=8&side=base", "");
    defer def_base_missing.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", def_base_missing.status);
    try std.testing.expect(std.mem.indexOf(u8, def_base_missing.body, "\"state\":\"unavailable\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, def_base_missing.body, "\"locations\":[]") != null);

    const base_symbols = [_]nav.Symbol{
        .{
            .name = "baseRun",
            .hover_md = "Base run doc",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 1, .start_col = 7, .end_line = 1, .end_col = 14 },
        },
    };
    const base_occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 1, .start_col = 7, .end_line = 1, .end_col = 14 },
            .symbol_id = 0,
            .is_definition = true,
        },
    };
    const base_files = [_]nav.FileInput{
        .{ .path = "src/Service.java", .occurrences = &base_occs },
    };
    var base_snap = try nav.Snapshot.buildAlloc(allocator, &base_files, &base_symbols);
    defer base_snap.deinit(allocator);
    try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_root, base_sha, &base_snap);

    var hover_base = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/hover?artifact=review.html&path=src%2FService.java&line=2&col=8&side=base", "");
    defer hover_base.deinit(allocator);
    try std.testing.expectEqualStrings("200 OK", hover_base.status);
    try std.testing.expect(std.mem.indexOf(u8, hover_base.body, "\"state\":\"ready\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, hover_base.body, "Base run doc") != null);

    var bad_side = try api.handle(allocator, io, &scanner, &store, "GET", "/api/review/definition?artifact=review.html&path=src%2FService.java&line=2&col=8&side=bogus", "");
    defer bad_side.deinit(allocator);
    try std.testing.expectEqualStrings("400 Bad Request", bad_side.status);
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
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"headReady\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"baseReady\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, status.body, "\"nav\":{\"state\":\"unavailable\"") != null);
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
