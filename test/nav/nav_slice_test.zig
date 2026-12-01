const std = @import("std");
const nav = @import("../../src/nav/nav_index.zig");
const nav_slice = @import("../../src/nav/nav_slice.zig");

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

fn fillVariedContent(buf: []u8, seed: u64) void {
    var prng = std.Random.DefaultPrng.init(seed);
    const rand = prng.random();
    const alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_ ;(){}\n";
    for (buf) |*b| {
        b.* = alphabet[rand.uintLessThan(usize, alphabet.len)];
    }
}

test "small repo embeds 100% of indexed files, deduplicates unchanged blobs, and round-trips gzip+base64" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try initGitRepo(allocator, io, repo_root);

    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/Shared.java", .data = "class Shared { static int answer() { return 42; } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/Changed.java", .data = "class Changed { int run() { return Shared.answer(); } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/OnlyBase.java", .data = "class OnlyBase {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/Util.java", .data = "class Util { static int id(int x) { return x; } }\n" });

    const base_sha = try commitAll(allocator, io, repo_root, "base");
    defer allocator.free(base_sha);

    try tmp.dir.writeFile(io, .{ .sub_path = "src/Changed.java", .data = "class Changed { int run() { return Shared.answer() + 1; } }\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/OnlyHead.java", .data = "class OnlyHead { int v() { return Shared.answer(); } }\n" });
    try tmp.dir.deleteFile(io, "src/OnlyBase.java");

    const head_sha = try commitAll(allocator, io, repo_root, "head");
    defer allocator.free(head_sha);

    const base_symbols = [_]nav.Symbol{
        .{
            .name = "Shared.answer",
            .hover_md = "```java\nstatic int answer()\n```",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 26, .end_line = 0, .end_col = 32 },
        },
        .{
            .name = "Changed.run",
            .hover_md = "int run()",
            .external = false,
            .def_file = 1,
            .def_range = .{ .start_line = 0, .start_col = 20, .end_line = 0, .end_col = 23 },
        },
        .{
            .name = "java.lang.Object",
            .hover_md = "```java\npublic class Object\n```\nRoot class.",
            .external = true,
        },
    };
    const base_files = [_]nav.FileInput{
        .{
            .path = "src/Shared.java",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 26, .end_line = 0, .end_col = 32 }, .symbol_id = 0, .is_definition = true },
            },
        },
        .{
            .path = "src/Changed.java",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 20, .end_line = 0, .end_col = 23 }, .symbol_id = 1, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 42, .end_line = 0, .end_col = 48 }, .symbol_id = 0, .is_definition = false },
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 5 }, .symbol_id = 2, .is_definition = false },
            },
        },
        .{
            .path = "src/OnlyBase.java",
            .occurrences = &.{},
        },
        .{
            .path = "src/Util.java",
            .occurrences = &.{},
        },
    };
    var base_snap = try nav.Snapshot.buildAlloc(allocator, &base_files, &base_symbols);
    defer base_snap.deinit(allocator);

    const head_symbols = [_]nav.Symbol{
        .{
            .name = "Shared.answer",
            .hover_md = "```java\nstatic int answer()\n```",
            .external = false,
            .def_file = 0,
            .def_range = .{ .start_line = 0, .start_col = 26, .end_line = 0, .end_col = 32 },
        },
        .{
            .name = "Changed.run",
            .hover_md = "int run() v2",
            .external = false,
            .def_file = 1,
            .def_range = .{ .start_line = 0, .start_col = 20, .end_line = 0, .end_col = 23 },
        },
        .{
            .name = "OnlyHead.v",
            .hover_md = "int v()",
            .external = false,
            .def_file = 2,
            .def_range = .{ .start_line = 0, .start_col = 21, .end_line = 0, .end_col = 22 },
        },
        .{
            .name = "java.lang.String",
            .hover_md = "```java\npublic final class String\n```",
            .external = true,
        },
    };
    const head_files = [_]nav.FileInput{
        .{
            .path = "src/Shared.java",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 26, .end_line = 0, .end_col = 32 }, .symbol_id = 0, .is_definition = true },
            },
        },
        .{
            .path = "src/Changed.java",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 20, .end_line = 0, .end_col = 23 }, .symbol_id = 1, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 42, .end_line = 0, .end_col = 48 }, .symbol_id = 0, .is_definition = false },
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 5 }, .symbol_id = 3, .is_definition = false },
            },
        },
        .{
            .path = "src/OnlyHead.java",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 21, .end_line = 0, .end_col = 22 }, .symbol_id = 2, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 40, .end_line = 0, .end_col = 46 }, .symbol_id = 0, .is_definition = false },
            },
        },
        .{
            .path = "src/Util.java",
            .occurrences = &.{},
        },
    };
    var head_snap = try nav.Snapshot.buildAlloc(allocator, &head_files, &head_symbols);
    defer head_snap.deinit(allocator);

    const diff_files = [_]nav_slice.DiffFile{
        .{ .old_path = "src/Changed.java", .new_path = "src/Changed.java" },
        .{ .old_path = "src/OnlyBase.java", .new_path = "" },
        .{ .old_path = "", .new_path = "src/OnlyHead.java" },
    };

    var payload = try nav_slice.buildEmbeddedPayloadAlloc(
        allocator,
        io,
        repo_root,
        base_sha,
        head_sha,
        &diff_files,
        &base_snap,
        &head_snap,
        nav_slice.default_budget_bytes,
    );
    defer payload.deinit(allocator);

    try std.testing.expectEqual(nav.SideState.ready, payload.head_status.state);
    try std.testing.expect(!payload.head_status.truncated);
    try std.testing.expectEqual(@as(u32, 4), payload.head_status.included_files);
    try std.testing.expectEqual(@as(u32, 4), payload.head_status.total_files);

    try std.testing.expectEqual(nav.SideState.ready, payload.base_status.state);
    try std.testing.expect(!payload.base_status.truncated);
    try std.testing.expectEqual(@as(u32, 4), payload.base_status.included_files);
    try std.testing.expectEqual(@as(u32, 4), payload.base_status.total_files);

    try std.testing.expectEqual(@as(usize, 6), payload.blob_count);
    try std.testing.expect(payload.payload_b64.len <= nav_slice.default_budget_bytes);

    var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, payload.payload_b64);
    defer bundle.deinit(allocator);

    try std.testing.expectEqual(@as(usize, 6), bundle.blobs.len);
    try std.testing.expectEqual(nav.SideState.ready, bundle.head_status.state);
    try std.testing.expectEqual(nav.SideState.ready, bundle.base_status.state);

    const head_shared_id = bundle.head.?.findFileId("src/Shared.java").?;
    const base_shared_id = bundle.base.?.findFileId("src/Shared.java").?;
    try std.testing.expectEqual(
        bundle.head.?.files[head_shared_id].blob_id,
        bundle.base.?.files[base_shared_id].blob_id,
    );

    const head_util_id = bundle.head.?.findFileId("src/Util.java").?;
    const base_util_id = bundle.base.?.findFileId("src/Util.java").?;
    try std.testing.expectEqual(
        bundle.head.?.files[head_util_id].blob_id,
        bundle.base.?.files[base_util_id].blob_id,
    );

    try std.testing.expectEqualStrings(
        "class Changed { int run() { return Shared.answer(); } }\n",
        bundle.blobFor(.base, "src/Changed.java").?,
    );
    try std.testing.expectEqualStrings(
        "class Changed { int run() { return Shared.answer() + 1; } }\n",
        bundle.blobFor(.head, "src/Changed.java").?,
    );
    try std.testing.expectEqualStrings(
        "class OnlyBase {}\n",
        bundle.blobFor(.base, "src/OnlyBase.java").?,
    );
    try std.testing.expectEqualStrings(
        "class OnlyHead { int v() { return Shared.answer(); } }\n",
        bundle.blobFor(.head, "src/OnlyHead.java").?,
    );

    const head_def = try bundle.definition(allocator, .head, "src/OnlyHead.java", 1, 41);
    defer head_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), head_def.locations.len);
    try std.testing.expectEqualStrings("src/Shared.java", head_def.locations[0].path);

    const head_refs = try bundle.references(allocator, .head, "src/Shared.java", 1, 27);
    defer head_refs.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 3), head_refs.locations.len);

    const base_ext_hover = try bundle.hover(allocator, .base, "src/Changed.java", 1, 1);
    defer base_ext_hover.deinit(allocator);
    try std.testing.expect(base_ext_hover.found);
    try std.testing.expect(base_ext_hover.external);
    try std.testing.expectEqualStrings("java.lang.Object", base_ext_hover.symbol_name);
    try std.testing.expectEqualStrings("```java\npublic class Object\n```\nRoot class.", base_ext_hover.markdown);

    const head_ext_hover = try bundle.hover(allocator, .head, "src/Changed.java", 1, 1);
    defer head_ext_hover.deinit(allocator);
    try std.testing.expect(head_ext_hover.found);
    try std.testing.expect(head_ext_hover.external);
    try std.testing.expectEqualStrings("java.lang.String", head_ext_hover.symbol_name);
}

test "BFS hop-0/hop-1/hop-2 ordering and strict budget cap enforcement with truncated status" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try initGitRepo(allocator, io, repo_root);

    const names = [_][]const u8{
        "f0_diff.txt",
        "f1_hop1.txt",
        "f2_hop2.txt",
        "f3_hop3.txt",
        "f4_hop4.txt",
        "f5_hop5.txt",
    };

    var content_buf: [1536]u8 = undefined;
    for (names, 0..) |name, idx| {
        fillVariedContent(&content_buf, 1000 + idx);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = &content_buf });
    }
    const head_sha = try commitAll(allocator, io, repo_root, "chain");
    defer allocator.free(head_sha);

    const symbols = [_]nav.Symbol{
        .{
            .name = "sym1",
            .hover_md = "defined in hop1",
            .external = false,
            .def_file = 1,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
        .{
            .name = "sym2",
            .hover_md = "defined in hop2",
            .external = false,
            .def_file = 2,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
        .{
            .name = "sym3",
            .hover_md = "defined in hop3",
            .external = false,
            .def_file = 3,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
        .{
            .name = "sym4",
            .hover_md = "defined in hop4",
            .external = false,
            .def_file = 4,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
        .{
            .name = "sym5",
            .hover_md = "defined in hop5",
            .external = false,
            .def_file = 5,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
        .{
            .name = "ext.lib.Api",
            .hover_md = "external api docs",
            .external = true,
        },
    };

    const files = [_]nav.FileInput{
        .{
            .path = "f5_hop5.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 4, .is_definition = true },
            },
        },
        .{
            .path = "f1_hop1.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 0, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 5, .end_line = 0, .end_col = 9 }, .symbol_id = 1, .is_definition = false },
            },
        },
        .{
            .path = "f2_hop2.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 1, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 5, .end_line = 0, .end_col = 9 }, .symbol_id = 2, .is_definition = false },
            },
        },
        .{
            .path = "f3_hop3.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 2, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 5, .end_line = 0, .end_col = 9 }, .symbol_id = 3, .is_definition = false },
            },
        },
        .{
            .path = "f4_hop4.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 3, .is_definition = true },
                .{ .range = .{ .start_line = 0, .start_col = 5, .end_line = 0, .end_col = 9 }, .symbol_id = 4, .is_definition = false },
            },
        },
        .{
            .path = "f0_diff.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 0, .is_definition = false },
                .{ .range = .{ .start_line = 0, .start_col = 10, .end_line = 0, .end_col = 15 }, .symbol_id = 5, .is_definition = false },
            },
        },
    };

    var fixed_symbols = symbols;
    fixed_symbols[0].def_file = 1;
    fixed_symbols[1].def_file = 2;
    fixed_symbols[2].def_file = 3;
    fixed_symbols[3].def_file = 4;
    fixed_symbols[4].def_file = 0;

    var head_snap = try nav.Snapshot.buildAlloc(allocator, &files, &fixed_symbols);
    defer head_snap.deinit(allocator);

    const diff_files = [_]nav_slice.DiffFile{
        .{ .old_path = "", .new_path = "f0_diff.txt" },
    };

    var full_payload = try nav_slice.buildEmbeddedPayloadAlloc(
        allocator,
        io,
        repo_root,
        null,
        head_sha,
        &diff_files,
        null,
        &head_snap,
        nav_slice.default_budget_bytes,
    );
    defer full_payload.deinit(allocator);
    try std.testing.expectEqual(@as(u32, 6), full_payload.head_status.included_files);
    try std.testing.expect(!full_payload.head_status.truncated);

    const budget_bytes: usize = full_payload.payload_b64.len / 2;
    var sliced = try nav_slice.buildEmbeddedPayloadAlloc(
        allocator,
        io,
        repo_root,
        null,
        head_sha,
        &diff_files,
        null,
        &head_snap,
        budget_bytes,
    );
    defer sliced.deinit(allocator);

    try std.testing.expect(sliced.payload_b64.len <= budget_bytes);
    try std.testing.expect(sliced.compressed_bytes <= budget_bytes);
    try std.testing.expect(sliced.head_status.truncated);
    try std.testing.expectEqual(nav.SideState.sliced, sliced.head_status.state);
    try std.testing.expectEqual(@as(u32, 6), sliced.head_status.total_files);
    try std.testing.expect(sliced.head_status.included_files >= 2);
    try std.testing.expect(sliced.head_status.included_files < 6);
    try std.testing.expectEqual(nav.SideState.unavailable, sliced.base_status.state);

    var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, sliced.payload_b64);
    defer bundle.deinit(allocator);

    try std.testing.expect(bundle.base == null);
    try std.testing.expect(bundle.head.?.truncated);
    try std.testing.expect(bundle.head.?.findFileId("f0_diff.txt") != null);
    try std.testing.expect(bundle.head.?.findFileId("f1_hop1.txt") != null);
    try std.testing.expect(bundle.head.?.findFileId("f5_hop5.txt") == null);

    const ext_hover = try bundle.hover(allocator, .head, "f0_diff.txt", 1, 11);
    defer ext_hover.deinit(allocator);
    try std.testing.expect(ext_hover.found);
    try std.testing.expect(ext_hover.external);
    try std.testing.expectEqualStrings("external api docs", ext_hover.markdown);

    const hop1_def = try bundle.definition(allocator, .head, "f0_diff.txt", 1, 1);
    defer hop1_def.deinit(allocator);
    try std.testing.expectEqual(@as(usize, 1), hop1_def.locations.len);
    try std.testing.expectEqualStrings("f1_hop1.txt", hop1_def.locations[0].path);

    if (bundle.head.?.findFileId("f2_hop2.txt") == null) {
        const excluded_def = try bundle.definition(allocator, .head, "f1_hop1.txt", 1, 6);
        defer excluded_def.deinit(allocator);
        try std.testing.expectEqual(@as(usize, 0), excluded_def.locations.len);

        const excluded_hover = try bundle.hover(allocator, .head, "f1_hop1.txt", 1, 6);
        defer excluded_hover.deinit(allocator);
        try std.testing.expect(excluded_hover.found);
        try std.testing.expectEqualStrings("defined in hop2", excluded_hover.markdown);
    }
}

test "dual-side truncation retains all hop-0 diff files before hop-1+ files" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const repo_root = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    try initGitRepo(allocator, io, repo_root);

    var buf: [1024]u8 = undefined;
    const file_names = [_][]const u8{ "diff_a.txt", "diff_b.txt", "dep_1.txt", "dep_2.txt" };
    for (file_names, 0..) |name, idx| {
        fillVariedContent(&buf, 200 + idx);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = &buf });
    }
    const base_sha = try commitAll(allocator, io, repo_root, "base");
    defer allocator.free(base_sha);

    fillVariedContent(&buf, 300);
    try tmp.dir.writeFile(io, .{ .sub_path = "diff_a.txt", .data = &buf });
    fillVariedContent(&buf, 301);
    try tmp.dir.writeFile(io, .{ .sub_path = "diff_b.txt", .data = &buf });
    const head_sha = try commitAll(allocator, io, repo_root, "head");
    defer allocator.free(head_sha);

    const symbols = [_]nav.Symbol{
        .{
            .name = "dep1_fn",
            .hover_md = "dep1",
            .external = false,
            .def_file = 2,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
        .{
            .name = "dep2_fn",
            .hover_md = "dep2",
            .external = false,
            .def_file = 3,
            .def_range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 },
        },
    };
    const files = [_]nav.FileInput{
        .{
            .path = "diff_a.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 0, .is_definition = false },
            },
        },
        .{
            .path = "diff_b.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 1, .is_definition = false },
            },
        },
        .{
            .path = "dep_1.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 0, .is_definition = true },
            },
        },
        .{
            .path = "dep_2.txt",
            .occurrences = &.{
                .{ .range = .{ .start_line = 0, .start_col = 0, .end_line = 0, .end_col = 4 }, .symbol_id = 1, .is_definition = true },
            },
        },
    };
    var base_snap = try nav.Snapshot.buildAlloc(allocator, &files, &symbols);
    defer base_snap.deinit(allocator);
    var head_snap = try nav.Snapshot.buildAlloc(allocator, &files, &symbols);
    defer head_snap.deinit(allocator);

    const diff_only_files = [_]nav_slice.DiffFile{
        .{ .old_path = "diff_a.txt", .new_path = "diff_a.txt" },
        .{ .old_path = "diff_b.txt", .new_path = "diff_b.txt" },
    };
    const hop0_symbols = [_]nav.Symbol{
        .{ .name = "dep1_fn", .hover_md = "dep1", .external = false },
        .{ .name = "dep2_fn", .hover_md = "dep2", .external = false },
    };
    const hop0_only_files = [_]nav.FileInput{ files[0], files[1] };
    var hop0_base = try nav.Snapshot.buildAlloc(allocator, &hop0_only_files, &hop0_symbols);
    defer hop0_base.deinit(allocator);
    var hop0_head = try nav.Snapshot.buildAlloc(allocator, &hop0_only_files, &hop0_symbols);
    defer hop0_head.deinit(allocator);

    var hop0_payload = try nav_slice.buildEmbeddedPayloadAlloc(
        allocator,
        io,
        repo_root,
        base_sha,
        head_sha,
        &diff_only_files,
        &hop0_base,
        &hop0_head,
        nav_slice.default_budget_bytes,
    );
    defer hop0_payload.deinit(allocator);

    const tight_budget = hop0_payload.payload_b64.len + 256;
    var sliced = try nav_slice.buildEmbeddedPayloadAlloc(
        allocator,
        io,
        repo_root,
        base_sha,
        head_sha,
        &diff_only_files,
        &base_snap,
        &head_snap,
        tight_budget,
    );
    defer sliced.deinit(allocator);

    try std.testing.expect(sliced.payload_b64.len <= tight_budget);
    try std.testing.expect(sliced.head_status.truncated);
    try std.testing.expect(sliced.base_status.truncated);

    var bundle = try nav_slice.decodeEmbeddedPayloadAlloc(allocator, sliced.payload_b64);
    defer bundle.deinit(allocator);

    try std.testing.expect(bundle.head.?.findFileId("diff_a.txt") != null);
    try std.testing.expect(bundle.head.?.findFileId("diff_b.txt") != null);
    try std.testing.expect(bundle.base.?.findFileId("diff_a.txt") != null);
    try std.testing.expect(bundle.base.?.findFileId("diff_b.txt") != null);
}

test "decodeEmbeddedPayloadAlloc rejects invalid base64, invalid gzip, and tiny budget returns BudgetTooSmall" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectError(error.InvalidBase64, nav_slice.decodeEmbeddedPayloadAlloc(allocator, "not!valid!b64"));

    const bad_gzip_b64 = "aGVsbG8gd29ybGQ=";
    try std.testing.expectError(error.InvalidGzip, nav_slice.decodeEmbeddedPayloadAlloc(allocator, bad_gzip_b64));

    try std.testing.expectError(
        error.BudgetTooSmall,
        nav_slice.buildEmbeddedPayloadAlloc(
            allocator,
            io,
            "/tmp",
            null,
            null,
            &.{},
            null,
            null,
            16,
        ),
    );
}
