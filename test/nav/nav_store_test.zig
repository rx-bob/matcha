const std = @import("std");
const nav = @import("../../src/nav/nav_index.zig");
const scip_proto = @import("../../src/nav/scip_proto.zig");
const nav_store = @import("../../src/nav/nav_store.zig");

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

fn buildTestScipIndex(allocator: std.mem.Allocator, file_path: []const u8, sym_name: []const u8, doc_text: []const u8) ![]u8 {
    const scip_sym = try std.fmt.allocPrint(allocator, "scip-java maven com.example app 1.0.0 com/example/{s}.", .{sym_name});
    defer allocator.free(scip_sym);

    var occ_def_pb: ProtoBuilder = .{};
    defer occ_def_pb.deinit(allocator);
    try occ_def_pb.appendPackedInt32Field(allocator, 1, &.{ 1, 4, 12 });
    try occ_def_pb.appendBytesField(allocator, 2, scip_sym);
    try occ_def_pb.appendInt32Field(allocator, 3, scip_proto.SymbolRole.definition);

    var occ_ref_pb: ProtoBuilder = .{};
    defer occ_ref_pb.deinit(allocator);
    try occ_ref_pb.appendPackedInt32Field(allocator, 1, &.{ 5, 8, 16 });
    try occ_ref_pb.appendBytesField(allocator, 2, scip_sym);
    try occ_ref_pb.appendInt32Field(allocator, 3, scip_proto.SymbolRole.read_access);

    var sym_info_pb: ProtoBuilder = .{};
    defer sym_info_pb.deinit(allocator);
    try sym_info_pb.appendBytesField(allocator, 1, scip_sym);
    try sym_info_pb.appendBytesField(allocator, 3, doc_text);
    try sym_info_pb.appendBytesField(allocator, 7, sym_name);

    var doc_pb: ProtoBuilder = .{};
    defer doc_pb.deinit(allocator);
    try doc_pb.appendBytesField(allocator, 1, file_path);
    try doc_pb.appendBytesField(allocator, 2, occ_def_pb.buf.items);
    try doc_pb.appendBytesField(allocator, 2, occ_ref_pb.buf.items);
    try doc_pb.appendBytesField(allocator, 3, sym_info_pb.buf.items);
    try doc_pb.appendBytesField(allocator, 4, "java");

    var index_pb: ProtoBuilder = .{};
    errdefer index_pb.deinit(allocator);
    try index_pb.appendBytesField(allocator, 2, doc_pb.buf.items);
    return index_pb.buf.toOwnedSlice(allocator);
}

fn buildTestSnapshot(allocator: std.mem.Allocator, file_path: []const u8, sym_name: []const u8, hover_md: []const u8) !nav.Snapshot {
    const symbols = [_]nav.Symbol{
        .{
            .name = sym_name,
            .hover_md = hover_md,
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 12 },
        },
    };
    const occs = [_]nav.Occurrence{
        .{
            .range = .{ .start_line = 1, .start_col = 4, .end_line = 1, .end_col = 12 },
            .symbol_id = 0,
            .is_definition = true,
        },
        .{
            .range = .{ .start_line = 5, .start_col = 8, .end_line = 5, .end_col = 16 },
            .symbol_id = 0,
            .is_definition = false,
        },
    };
    const files = [_]nav.FileInput{
        .{ .path = file_path, .occurrences = &occs },
    };
    return nav.Snapshot.buildAlloc(allocator, &files, &symbols);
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

test "cache path helpers resolve XDG_CACHE_HOME fallback and deterministic repo hashes" {
    const allocator = std.testing.allocator;

    const xdg = try nav_store.cacheRootFromValuesAlloc(allocator, "/var/cache/", "/Users/bob");
    defer allocator.free(xdg);
    try std.testing.expectEqualStrings("/var/cache/matcha/scip", xdg);

    const fallback = try nav_store.cacheRootFromValuesAlloc(allocator, "relative/path", "/Users/bob/");
    defer allocator.free(fallback);
    try std.testing.expectEqualStrings("/Users/bob/.cache/matcha/scip", fallback);

    const empty_xdg = try nav_store.cacheRootFromValuesAlloc(allocator, "", "/Users/bob");
    defer allocator.free(empty_xdg);
    try std.testing.expectEqualStrings("/Users/bob/.cache/matcha/scip", empty_xdg);

    const sha_upper = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA";
    const sha_lower = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    const dir_a = try nav_store.cacheDirAlloc(allocator, "/tmp/cache", "/workspace/repo/", sha_upper);
    defer allocator.free(dir_a);
    const dir_b = try nav_store.cacheDirAlloc(allocator, "/tmp/cache/", "/workspace/repo", sha_lower);
    defer allocator.free(dir_b);
    try std.testing.expectEqualStrings(dir_a, dir_b);
    try std.testing.expect(std.mem.endsWith(u8, dir_a, "/" ++ sha_lower));

    try std.testing.expectError(error.InvalidRepoRoot, nav_store.cacheDirAlloc(allocator, "/tmp/cache", "relative/repo", sha_lower));
    try std.testing.expectError(error.InvalidSha, nav_store.cacheDirAlloc(allocator, "/tmp/cache", "/workspace/repo", "badsha"));
    try std.testing.expectError(error.InvalidCacheRoot, nav_store.repoCacheDirAlloc(allocator, "relative", "/workspace/repo"));

    const live_root = nav_store.cacheRootAlloc(allocator) catch return;
    defer allocator.free(live_root);
    try std.testing.expect(std.mem.endsWith(u8, live_root, "/matcha/scip"));
}

test "readGitBlob reads across commits on dirty working tree and rejects invalid inputs, binary files, and truncates UTF-8" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];

    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "init", "-q" });
        allocator.free(out);
    }
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "config", "user.email", "test@example.com" });
        allocator.free(out);
    }
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "config", "user.name", "Test User" });
        allocator.free(out);
    }

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.createDirPath(io, "assets");
    try tmp.dir.createDirPath(io, "docs");

    try tmp.dir.writeFile(io, .{ .sub_path = "src/App.java", .data = "class App {\n    int v1() { return 1; }\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/Deleted.java", .data = "class Deleted {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "assets/icon.bin", .data = "\x89PNG\r\n\x1a\n\x00\xff\xfe" });

    const large_len = nav_store.max_source_file_bytes + 64;
    const large_buf = try allocator.alloc(u8, large_len);
    defer allocator.free(large_buf);
    @memset(large_buf, 'a');
    const emoji_offset = nav_store.max_source_file_bytes - 2;
    @memcpy(large_buf[emoji_offset .. emoji_offset + 4], "\xf0\x9f\x98\x80");
    try tmp.dir.writeFile(io, .{ .sub_path = "docs/large.txt", .data = large_buf });

    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "add", "." });
        allocator.free(out);
    }
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "commit", "-q", "-m", "base" });
        allocator.free(out);
    }
    const base_raw = try runGit(allocator, io, repo_root, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(base_raw);
    const base_sha = std.mem.trimEnd(u8, base_raw, "\r\n");

    try tmp.dir.writeFile(io, .{ .sub_path = "src/App.java", .data = "class App {\n    int v2() { return 2; }\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/Added.java", .data = "class Added {}\n" });
    try tmp.dir.deleteFile(io, "src/Deleted.java");
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "add", "-A" });
        allocator.free(out);
    }
    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "commit", "-q", "-m", "head" });
        allocator.free(out);
    }
    const head_raw = try runGit(allocator, io, repo_root, &.{ "git", "rev-parse", "HEAD" });
    defer allocator.free(head_raw);
    const head_sha = std.mem.trimEnd(u8, head_raw, "\r\n");

    {
        const out = try runGit(allocator, io, repo_root, &.{ "git", "checkout", "-q", "-b", "other", base_sha });
        allocator.free(out);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/App.java", .data = "dirty uncommitted edit" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/Untracked.java", .data = "class Untracked {}\n" });

    const base_app = try nav_store.readGitBlob(allocator, io, repo_root, base_sha, "src/App.java");
    defer base_app.deinit(allocator);
    try std.testing.expectEqualStrings("src/App.java", base_app.path);
    try std.testing.expectEqualStrings("java", base_app.language);
    try std.testing.expectEqualStrings("class App {\n    int v1() { return 1; }\n}\n", base_app.content);
    try std.testing.expectEqual(@as(usize, 3), base_app.lineCount);
    try std.testing.expect(!base_app.truncated);

    const head_app = try nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/App.java");
    defer head_app.deinit(allocator);
    try std.testing.expectEqualStrings("class App {\n    int v2() { return 2; }\n}\n", head_app.content);
    try std.testing.expect(!head_app.truncated);

    const head_added = try nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/Added.java");
    defer head_added.deinit(allocator);
    try std.testing.expectEqualStrings("class Added {}\n", head_added.content);

    const base_deleted = try nav_store.readGitBlob(allocator, io, repo_root, base_sha, "src/Deleted.java");
    defer base_deleted.deinit(allocator);
    try std.testing.expectEqualStrings("class Deleted {}\n", base_deleted.content);

    try std.testing.expectError(error.SourceNotFound, nav_store.readGitBlob(allocator, io, repo_root, base_sha, "src/Added.java"));
    try std.testing.expectError(error.SourceNotFound, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/Deleted.java"));
    try std.testing.expectError(error.SourceNotFound, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/Untracked.java"));

    try std.testing.expectError(error.BinaryFile, nav_store.readGitBlob(allocator, io, repo_root, base_sha, "assets/icon.bin"));

    const large_src = try nav_store.readGitBlob(allocator, io, repo_root, base_sha, "docs/large.txt");
    defer large_src.deinit(allocator);
    try std.testing.expect(large_src.truncated);
    try std.testing.expectEqual(emoji_offset, large_src.content.len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(large_src.content));

    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "../secret"));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/../App.java"));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "/etc/passwd"));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/App\x00.java"));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src\\App.java"));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "./src/App.java"));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, ""));
    try std.testing.expectError(error.InvalidPath, nav_store.readGitBlob(allocator, io, repo_root, head_sha, "src/"));

    try std.testing.expectError(error.InvalidSha, nav_store.readGitBlob(allocator, io, repo_root, "not-a-sha", "src/App.java"));
    try std.testing.expectError(error.InvalidSha, nav_store.readGitBlob(allocator, io, repo_root, "zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz", "src/App.java"));
    try std.testing.expectError(error.InvalidRepoRoot, nav_store.readGitBlob(allocator, io, "relative/repo", head_sha, "src/App.java"));
}

test "Store lazily loads nav.json and index.scip, reports status, and evicts LRU entries at capacity 4" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);
    const repo_root = "/workspace/demo-repo";

    const shas = [_][]const u8{
        "0000000000000000000000000000000000000000",
        "1111111111111111111111111111111111111111",
        "2222222222222222222222222222222222222222",
        "3333333333333333333333333333333333333333",
        "4444444444444444444444444444444444444444",
    };
    const missing_sha = "ffffffffffffffffffffffffffffffffffffffff";

    for (shas[0..4], 0..) |sha, i| {
        const sym_name = try std.fmt.allocPrint(allocator, "sym{d}", .{i});
        defer allocator.free(sym_name);
        const doc_md = try std.fmt.allocPrint(allocator, "doc for sym{d}", .{i});
        defer allocator.free(doc_md);
        var snap = try buildTestSnapshot(allocator, "src/Main.java", sym_name, doc_md);
        defer snap.deinit(allocator);
        try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_root, sha, &snap);
    }

    const scip_dir_4 = try nav_store.cacheDirAlloc(allocator, cache_root, repo_root, shas[4]);
    defer allocator.free(scip_dir_4);
    {
        var dir = try std.Io.Dir.cwd().createDirPathOpen(io, scip_dir_4, .{ .permissions = .fromMode(0o700) });
        defer dir.close(io);
        const scip_bytes = try buildTestScipIndex(allocator, "src/Main.java", "scipSym4", "Compiled from index.scip");
        defer allocator.free(scip_bytes);
        try dir.writeFile(io, .{ .sub_path = nav_store.scip_file_name, .data = scip_bytes });
    }

    var store = try nav_store.Store.init(allocator, io, cache_root);
    defer store.deinit();

    const pre_status = try store.status(repo_root, shas[4], shas[0]);
    try std.testing.expect(pre_status.head.available);
    try std.testing.expect(pre_status.head.has_scip);
    try std.testing.expect(!pre_status.head.has_nav_json);
    try std.testing.expect(!pre_status.head.in_memory);
    try std.testing.expect(pre_status.base.available);
    try std.testing.expect(pre_status.base.has_nav_json);
    try std.testing.expect(!pre_status.base.has_scip);
    try std.testing.expect(!pre_status.base.in_memory);

    const miss_status = try store.status(repo_root, missing_sha, null);
    try std.testing.expect(!miss_status.head.available);
    try std.testing.expect(!miss_status.base.available);

    try std.testing.expect((try store.definition(allocator, repo_root, missing_sha, "src/Main.java", 6, 9)) == null);
    try std.testing.expectEqual(@as(usize, 0), store.cachedCount());

    for (shas[0..4]) |sha| {
        const defs = (try store.definition(allocator, repo_root, sha, "src/Main.java", 6, 9)).?;
        defer defs.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 1), defs.locations.len);
        try std.testing.expectEqual(@as(u32, 2), defs.locations[0].start_line);
    }
    try std.testing.expectEqual(@as(usize, 4), store.cachedCount());

    const touched_hover = (try store.hover(allocator, repo_root, shas[0], "src/Main.java", 6, 9)).?;
    defer touched_hover.deinit(allocator);
    try std.testing.expectEqualStrings("sym0", touched_hover.symbol_name);
    try std.testing.expectEqualStrings("doc for sym0", touched_hover.markdown);

    const scip_defs = (try store.definition(allocator, repo_root, shas[4], "src/Main.java", 6, 9)).?;
    defer scip_defs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), scip_defs.locations.len);
    try std.testing.expectEqualStrings("src/Main.java", scip_defs.locations[0].path);

    const scip_refs = (try store.references(allocator, repo_root, shas[4], "src/Main.java", 2, 5)).?;
    defer scip_refs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 2), scip_refs.locations.len);

    const scip_hover = (try store.hover(allocator, repo_root, shas[4], "src/Main.java", 6, 9)).?;
    defer scip_hover.deinit(allocator);
    try std.testing.expectEqualStrings("scipSym4", scip_hover.symbol_name);
    try std.testing.expectEqualStrings("Compiled from index.scip", scip_hover.markdown);

    try std.testing.expectEqual(@as(usize, 4), store.cachedCount());
    try std.testing.expect(try store.isCachedInMemory(repo_root, shas[0]));
    try std.testing.expect(!(try store.isCachedInMemory(repo_root, shas[1])));
    try std.testing.expect(try store.isCachedInMemory(repo_root, shas[2]));
    try std.testing.expect(try store.isCachedInMemory(repo_root, shas[3]));
    try std.testing.expect(try store.isCachedInMemory(repo_root, shas[4]));

    const post_status = try store.status(repo_root, shas[4], shas[1]);
    try std.testing.expect(post_status.head.in_memory);
    try std.testing.expect(!post_status.base.in_memory);
    try std.testing.expect(post_status.base.available);

    try store.invalidate(repo_root, shas[4]);
    try std.testing.expect(!(try store.isCachedInMemory(repo_root, shas[4])));
    try std.testing.expectEqual(@as(usize, 3), store.cachedCount());
}

const WorkerCtx = struct {
    store: *nav_store.Store,
    allocator: std.mem.Allocator,
    repo_root: []const u8,
    shas: []const []const u8,
    start_idx: usize,
    failed: std.atomic.Value(bool) = .init(false),

    fn run(ctx: *WorkerCtx) void {
        for (0..12) |step| {
            const sha = ctx.shas[(ctx.start_idx + step) % ctx.shas.len];
            const defs = ctx.store.definition(ctx.allocator, ctx.repo_root, sha, "src/Main.java", 6, 9) catch {
                ctx.failed.store(true, .release);
                return;
            };
            if (defs) |res| {
                defer res.deinit(ctx.allocator);
                if (res.locations.len != 1) {
                    ctx.failed.store(true, .release);
                    return;
                }
            } else {
                ctx.failed.store(true, .release);
                return;
            }
            const hov = ctx.store.hover(ctx.allocator, ctx.repo_root, sha, "src/Main.java", 6, 9) catch {
                ctx.failed.store(true, .release);
                return;
            };
            if (hov) |res| {
                defer res.deinit(ctx.allocator);
                if (!res.found) {
                    ctx.failed.store(true, .release);
                    return;
                }
            } else {
                ctx.failed.store(true, .release);
                return;
            }
        }
    }
};

test "Store concurrent queries with LRU eviction are thread-safe and leak-free" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const cache_root = try std.fs.path.join(allocator, &.{ tmp_root, "cache" });
    defer allocator.free(cache_root);
    const repo_root = "/workspace/concurrent-repo";

    const shas = [_][]const u8{
        "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "cccccccccccccccccccccccccccccccccccccccc",
        "dddddddddddddddddddddddddddddddddddddddd",
        "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee",
        "1234567890abcdef1234567890abcdef12345678",
    };

    for (shas, 0..) |sha, i| {
        const sym_name = try std.fmt.allocPrint(allocator, "cSym{d}", .{i});
        defer allocator.free(sym_name);
        var snap = try buildTestSnapshot(allocator, "src/Main.java", sym_name, "concurrent doc");
        defer snap.deinit(allocator);
        try nav_store.writeSnapshotCache(allocator, io, cache_root, repo_root, sha, &snap);
    }

    var store = try nav_store.Store.init(allocator, io, cache_root);
    defer store.deinit();

    var contexts = [_]WorkerCtx{
        .{ .store = &store, .allocator = allocator, .repo_root = repo_root, .shas = &shas, .start_idx = 0 },
        .{ .store = &store, .allocator = allocator, .repo_root = repo_root, .shas = &shas, .start_idx = 1 },
        .{ .store = &store, .allocator = allocator, .repo_root = repo_root, .shas = &shas, .start_idx = 2 },
        .{ .store = &store, .allocator = allocator, .repo_root = repo_root, .shas = &shas, .start_idx = 3 },
    };

    var threads: [4]std.Thread = undefined;
    for (&contexts, 0..) |*ctx, i| {
        threads[i] = try std.Thread.spawn(.{}, WorkerCtx.run, .{ctx});
    }
    for (&threads) |thread| thread.join();

    for (&contexts) |*ctx| {
        try std.testing.expect(!ctx.failed.load(.acquire));
    }
    try std.testing.expectEqual(@as(usize, nav_store.max_cached_snapshots), store.cachedCount());
}
